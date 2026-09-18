"""Server-side event publication.

Events are emitted only after the database transaction that caused them has
committed (``transaction.on_commit``), so a client never sees a state change
that was rolled back, and every state change made through the domain layer is
broadcast by the server regardless of which client (or scheduled job) made it.
"""

import logging
import uuid

from asgiref.sync import async_to_sync
from channels.layers import get_channel_layer
from django.db import transaction
from django.utils import timezone

logger = logging.getLogger(__name__)


class EventType:
    """Presence-only protocol. Dispatch/offer/pickup event types were removed
    with the dispatch subsystem -- see docs/DISPATCH.md for the retired
    behavior and docs/REALTIME.md for the current event catalogue.
    """

    PASSENGER_ADDED = "passenger_added"
    PASSENGER_UPDATED = "passenger_updated"
    PASSENGER_REMOVED = "passenger_removed"
    DRIVER_UPDATED = "driver_updated"
    DRIVER_REMOVED = "driver_removed"


class Topic:
    PASSENGERS = "passengers"
    FLEET = "fleet"
    MY_REQUESTS = "my_requests"


def _send(group: str, message: dict):
    layer = get_channel_layer()
    if layer is None:
        return
    try:
        async_to_sync(layer.group_send)(group, message)
    except Exception:  # never fail a committed request because Redis hiccuped
        logger.exception("realtime publish failed for group %s", group)


def publish_event(group: str, *, topic: str, event_type: str, service_id, direction: str, data: dict, reason: str | None = None):
    event = {
        "type": event_type,
        "topic": topic,
        "event_id": str(uuid.uuid4()),
        "occurred_at": timezone.now().isoformat(),
        "service_id": str(service_id),
        "direction": direction,
        "data": data,
    }
    if reason:
        event["reason"] = reason
    transaction.on_commit(lambda: _send(group, {"type": "realtime.event", "topic": topic, "event": event}))


def publish_revoke(group: str, *, topic: str, reason: str):
    transaction.on_commit(lambda: _send(group, {"type": "realtime.revoke", "topic": topic, "reason": reason}))
