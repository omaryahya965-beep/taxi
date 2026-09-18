"""WebSocket endpoint ``/ws/v1/realtime/``.

Protocol (JSON text frames)::

    client → {"action": "auth", "scheme": "bearer" | "guest", "token": "..."}      (first frame, within timeout)
    server ← {"type": "auth_ok", "role": "driver" | "passenger"}

    client → {"action": "subscribe", "topic": "passengers"}                         driver only; partition is
                                                                                     derived from the driver row
    client → {"action": "subscribe", "topic": "fleet", "service_id": "...", "direction": "a_to_b"}
    client → {"action": "subscribe", "topic": "my_requests"}                        passenger only
    server ← {"type": "subscribed", "topic": "...", "service_id": "...", "direction": "..."}
    server ← {"type": "subscription_denied", "topic": "...", "code": "...", "message": "..."}
    server ← {"type": "subscription_revoked", "topic": "...", "reason": "..."}      re-subscribe + resync

    client → {"action": "unsubscribe", "topic": "..."}
    client → {"action": "ping"}   server ← {"type": "pong", "server_time": "..."}

    server ← {"type": "<event>", "topic": "...", "event_id", "occurred_at", "service_id", "direction", "data", "reason"?}

Close codes: 4400 protocol error, 4401 auth failed / token expired, 4408 auth timeout.

Clients must fetch a REST snapshot after every ``subscribed`` frame (initial and
after reconnect) because events sent while disconnected are not replayed.
"""

import asyncio
import logging
import time

from autobahn.exception import Disconnected
from channels.db import database_sync_to_async
from channels.generic.websocket import AsyncJsonWebsocketConsumer
from django.conf import settings
from django.utils import timezone
from rest_framework_simplejwt.exceptions import TokenError
from rest_framework_simplejwt.tokens import AccessToken

from common.choices import Direction
from realtime.groups import fleet_group, guest_group, passengers_group, user_group
from realtime.publisher import Topic

logger = logging.getLogger(__name__)

CLOSE_PROTOCOL = 4400
CLOSE_UNAUTHORIZED = 4401
CLOSE_AUTH_TIMEOUT = 4408


@database_sync_to_async
def _resolve_driver_user(user_id):
    from accounts.models import User

    user = User.objects.filter(pk=user_id, is_active=True).select_related("driver_profile").first()
    if user is None or not user.is_driver:
        return None
    return user


@database_sync_to_async
def _resolve_guest(token):
    from passengers.models import GuestPassenger

    guest = GuestPassenger.from_token(token)
    if guest is None or guest.is_blocked:
        return None
    guest.touch()
    return guest


@database_sync_to_async
def _driver_partition(user_id):
    from drivers.models import Driver

    driver = Driver.objects.filter(user_id=user_id).only("service_id", "direction", "status").first()
    if driver is None or not driver.is_on_shift:
        return None
    return str(driver.service_id), driver.direction


@database_sync_to_async
def _service_is_active(service_id):
    from services.models import Service

    try:
        return Service.objects.active().filter(pk=service_id).exists()
    except Exception:  # malformed UUID
        return False


class RealtimeConsumer(AsyncJsonWebsocketConsumer):
    async def send_json(self, content, close=False):
        """Ignore sends to an already-closed socket.

        A client that unsubscribes and immediately disconnects (closing a tab,
        a hot restart, switching direction) can have its socket gone before
        the reply is written. Daphne raises ``Disconnected`` from deep inside
        the send path, which otherwise escapes ``dispatch`` and tears the
        consumer down with an unhandled-exception traceback. There is nothing
        to deliver to a socket that has gone away, so this is genuinely
        nothing to report -- but it must not look like a server fault, and it
        must not abort the rest of the handler.
        """
        try:
            await super().send_json(content, close)
        except Disconnected:
            logger.debug("dropped %s for a closed socket", content.get("type"))

    async def connect(self):
        self.role = None
        self.principal_id = None
        self.token_exp = None
        self.private_group = None
        self.topic_groups: dict[str, str] = {}
        await self.accept()
        self._auth_timer = asyncio.create_task(self._auth_timeout())

    async def _auth_timeout(self):
        await asyncio.sleep(settings.TRANSPORT["WS_AUTH_TIMEOUT_SECONDS"])
        if self.role is None:
            await self.close(code=CLOSE_AUTH_TIMEOUT)

    async def disconnect(self, code):
        timer = getattr(self, "_auth_timer", None)
        if timer:
            timer.cancel()
        for group in list(getattr(self, "topic_groups", {}).values()):
            await self.channel_layer.group_discard(group, self.channel_name)
        if getattr(self, "private_group", None):
            await self.channel_layer.group_discard(self.private_group, self.channel_name)

    # --- inbound -------------------------------------------------------------

    async def receive_json(self, content, **kwargs):
        if not isinstance(content, dict):
            await self.close(code=CLOSE_PROTOCOL)
            return
        action = content.get("action")

        if action == "auth":
            await self._handle_auth(content)
            return
        if self.role is None:
            await self.close(code=CLOSE_UNAUTHORIZED)
            return
        if await self._token_expired():
            return

        if action == "subscribe":
            await self._handle_subscribe(content)
        elif action == "unsubscribe":
            await self._unsubscribe(content.get("topic"))
        elif action == "ping":
            await self.send_json({"type": "pong", "server_time": timezone.now().isoformat()})
        else:
            await self.send_json({"type": "error", "code": "unknown_action", "message": "unknown action"})

    async def _handle_auth(self, content):
        if self.role is not None:
            await self.send_json({"type": "error", "code": "already_authenticated"})
            return
        scheme = content.get("scheme")
        token = content.get("token")
        if scheme == "bearer" and isinstance(token, str):
            try:
                access = AccessToken(token)
            except TokenError:
                await self.close(code=CLOSE_UNAUTHORIZED)
                return
            user = await _resolve_driver_user(access.get(settings.SIMPLE_JWT["USER_ID_CLAIM"]))
            if user is None:
                await self.close(code=CLOSE_UNAUTHORIZED)
                return
            self.role = "driver"
            self.principal_id = str(user.id)
            self.token_exp = int(access["exp"])
            self.private_group = user_group(user.id)
        elif scheme == "guest" and isinstance(token, str):
            guest = await _resolve_guest(token)
            if guest is None:
                await self.close(code=CLOSE_UNAUTHORIZED)
                return
            self.role = "passenger"
            self.principal_id = str(guest.id)
            self.private_group = guest_group(guest.id)
        else:
            await self.close(code=CLOSE_UNAUTHORIZED)
            return

        self._auth_timer.cancel()
        await self.channel_layer.group_add(self.private_group, self.channel_name)
        await self.send_json({"type": "auth_ok", "role": self.role, "token_expires_at": self.token_exp})

    async def _token_expired(self) -> bool:
        if self.token_exp is not None and time.time() >= self.token_exp:
            await self.send_json({"type": "error", "code": "token_expired", "message": "انتهت الجلسة"})
            await self.close(code=CLOSE_UNAUTHORIZED)
            return True
        return False

    async def _deny(self, topic, code, message):
        await self.send_json({"type": "subscription_denied", "topic": topic, "code": code, "message": message})

    async def _handle_subscribe(self, content):
        topic = content.get("topic")

        if topic == Topic.PASSENGERS:
            if self.role != "driver":
                await self._deny(topic, "forbidden", "غير مصرح")
                return
            partition = await _driver_partition(self.principal_id)
            if partition is None:
                await self._unsubscribe(topic, notify=False)
                await self._deny(topic, "driver_not_active", "ابدأ السيرفس أولاً")
                return
            service_id, direction = partition
            await self._join(topic, passengers_group(service_id, direction))
            await self.send_json({"type": "subscribed", "topic": topic, "service_id": service_id, "direction": direction})
            return

        if topic == Topic.FLEET:
            service_id = str(content.get("service_id") or "")
            direction = content.get("direction")
            if direction not in Direction.values or not await _service_is_active(service_id):
                await self._deny(topic, "invalid_partition", "المسار أو الاتجاه غير صالح")
                return
            await self._join(topic, fleet_group(service_id, direction))
            await self.send_json({"type": "subscribed", "topic": topic, "service_id": service_id, "direction": direction})
            return

        if topic == Topic.MY_REQUESTS:
            if self.role != "passenger":
                await self._deny(topic, "forbidden", "غير مصرح")
                return
            # Events already reach the private guest group; this just enables forwarding.
            self.topic_groups[topic] = self.private_group
            await self.send_json({"type": "subscribed", "topic": topic})
            return

        await self._deny(topic, "unknown_topic", "unknown topic")

    async def _join(self, topic, group):
        previous = self.topic_groups.get(topic)
        if previous and previous != group:
            await self.channel_layer.group_discard(previous, self.channel_name)
        await self.channel_layer.group_add(group, self.channel_name)
        self.topic_groups[topic] = group

    async def _unsubscribe(self, topic, notify=True):
        group = self.topic_groups.pop(topic, None)
        if group and group != self.private_group:
            await self.channel_layer.group_discard(group, self.channel_name)
        if notify and topic:
            await self.send_json({"type": "unsubscribed", "topic": topic})

    # --- channel-layer handlers ----------------------------------------------

    async def realtime_event(self, message):
        topic = message["topic"]
        if topic not in self.topic_groups:
            return
        if await self._token_expired():
            return
        await self.send_json(message["event"])

    async def realtime_revoke(self, message):
        topic = message["topic"]
        if topic in self.topic_groups:
            await self._unsubscribe(topic, notify=False)
            await self.send_json({"type": "subscription_revoked", "topic": topic, "reason": message.get("reason")})
