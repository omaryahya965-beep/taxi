import asyncio
import uuid

import pytest
from channels.db import database_sync_to_async
from channels.testing import WebsocketCommunicator
from rest_framework_simplejwt.tokens import AccessToken

from config.asgi import application
from drivers import shift
from passengers import lifecycle
from passengers.models import GuestPassenger

from .conftest import RAMALLAH, TIRA, make_driver

pytestmark = [pytest.mark.django_db(transaction=True), pytest.mark.asyncio]

HEADERS = [(b"host", b"localhost"), (b"origin", b"http://localhost")]


async def connect():
    comm = WebsocketCommunicator(application, "/ws/v1/realtime/", headers=HEADERS)
    connected, _ = await comm.connect()
    assert connected
    return comm


async def auth(comm, scheme, token):
    await comm.send_json_to({"action": "auth", "scheme": scheme, "token": token})
    return await comm.receive_json_from(timeout=3)


async def subscribe(comm, **payload):
    await comm.send_json_to({"action": "subscribe", **payload})
    return await comm.receive_json_from(timeout=3)


# Dispatch emits its own targeted events (offers, "searching for a driver")
# interleaved with the lifecycle events these tests assert on. They have their
# own coverage in test_dispatch.py, so they are skipped here by default.
DISPATCH_EVENTS = {
    "searching_driver",
    "passenger_offer",
    "passenger_offer_expired",
    "passenger_offer_revoked",
    "passenger_offer_status",
}


async def next_event(comm, timeout=3, *, include_dispatch=False):
    while True:
        message = await comm.receive_json_from(timeout=timeout)
        if include_dispatch or message.get("type") not in DISPATCH_EVENTS:
            return message


@database_sync_to_async
def create_service():
    from services.models import Service

    return Service.objects.create(slug=f"svc-{uuid.uuid4().hex[:6]}", name_ar="مسار", start_name="أ", end_name="ب")


@database_sync_to_async
def create_driver(email):
    return make_driver(email=email)


@database_sync_to_async
def create_guest():
    return GuestPassenger.create_with_token(uuid.uuid4())


@database_sync_to_async
def db(fn, *args, **kwargs):
    return fn(*args, **kwargs)


async def driver_socket(user, service=None, direction="a_to_b"):
    comm = await connect()
    assert (await auth(comm, "bearer", str(AccessToken.for_user(user))))["type"] == "auth_ok"
    if service is not None:
        await db(shift.start_service, user, service_id=service.id, direction=direction, latitude=RAMALLAH[0], longitude=RAMALLAH[1])
        reply = await subscribe(comm, topic="passengers")
        assert reply["type"] == "subscribed", reply
        assert reply["direction"] == direction
    return comm


async def test_passenger_event_lifecycle_reaches_driver_in_partition():
    service = await create_service()
    driver = await create_driver("ws-driver@example.com")
    guest, _ = await create_guest()
    comm = await driver_socket(driver, service)

    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    added = await next_event(comm)
    assert added["type"] == "passenger_added"
    assert added["topic"] == "passengers"
    assert added["data"]["id"] == str(req.id)
    # The shared partition broadcast never carries an exact point.
    assert added["data"]["latitude"] is None
    assert "passenger_id" not in added["data"]

    # This driver is eligible (on shift, same partition, inside the service
    # area) and so also receives a second, individually-targeted copy of the
    # same event carrying the real point -- every eligible driver sees a
    # WAITING passenger's marker, not only whoever ends up offered them.
    enriched = await next_event(comm)
    assert enriched["type"] == "passenger_added"
    assert enriched["data"]["id"] == str(req.id)
    assert enriched["data"]["latitude"] == pytest.approx(TIRA[0])

    offered = await next_event(comm, include_dispatch=True)
    assert offered["type"] == "passenger_offer"
    assert offered["data"]["request"]["id"] == str(req.id)
    assert offered["data"]["request"]["latitude"] == pytest.approx(TIRA[0])

    await db(lifecycle.acknowledge_request, driver, req.id)
    acked = await next_event(comm)
    assert acked["type"] == "passenger_acknowledged"

    await db(lifecycle.pickup_request, driver, req.id)
    picked = await next_event(comm)
    assert picked["type"] == "passenger_picked_up"
    await comm.disconnect()


async def test_cancel_is_broadcast_by_server_not_by_client():
    service = await create_service()
    driver = await create_driver("ws-cancel@example.com")
    guest, _ = await create_guest()
    comm = await driver_socket(driver, service)

    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    assert (await next_event(comm))["type"] == "passenger_added"
    # Eligible-driver enrichment duplicate for the same wait_here call.
    assert (await next_event(comm))["type"] == "passenger_added"
    await db(lifecycle.cancel_request, guest, req.id)
    removed = await next_event(comm)
    assert removed["type"] == "passenger_removed"
    assert removed["reason"] == "cancelled"
    # Removal payloads carry only what is needed to drop the marker.
    assert set(removed["data"]) == {"id", "status", "updated_at"}
    assert removed["data"]["id"] == str(req.id)
    assert removed["data"]["status"] == "cancelled"
    await comm.disconnect()


async def test_expiry_job_broadcasts_removal():
    from datetime import timedelta

    from django.utils import timezone

    from passengers.models import PassengerRequest

    service = await create_service()
    driver = await create_driver("ws-expire@example.com")
    guest, _ = await create_guest()
    comm = await driver_socket(driver, service)
    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    await next_event(comm)  # partition-wide passenger_added
    await next_event(comm)  # eligible-driver enrichment duplicate
    await db(lambda: PassengerRequest.objects.filter(pk=req.id).update(expires_at=timezone.now() - timedelta(seconds=1)))
    assert await db(lifecycle.expire_due_requests) == 1
    removed = await next_event(comm)
    assert (removed["type"], removed["reason"]) == ("passenger_removed", "expired")
    await comm.disconnect()


async def test_other_direction_and_other_service_receive_nothing():
    service = await create_service()
    other = await create_service()
    reverse_driver = await create_driver("ws-reverse@example.com")
    other_driver = await create_driver("ws-other@example.com")
    guest, _ = await create_guest()
    reverse = await driver_socket(reverse_driver, service, direction="b_to_a")
    elsewhere = await driver_socket(other_driver, other, direction="a_to_b")

    await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    assert await reverse.receive_nothing(timeout=0.5)
    assert await elsewhere.receive_nothing(timeout=0.5)
    await reverse.disconnect()
    await elsewhere.disconnect()


async def test_off_shift_driver_denied_and_guest_forbidden_from_passengers_topic():
    driver = await create_driver("ws-offshift@example.com")
    comm = await driver_socket(driver)
    denied = await subscribe(comm, topic="passengers")
    assert (denied["type"], denied["code"]) == ("subscription_denied", "driver_not_active")
    await comm.disconnect()

    _, token = await create_guest()
    guest_comm = await connect()
    assert (await auth(guest_comm, "guest", token))["role"] == "passenger"
    forbidden = await subscribe(guest_comm, topic="passengers")
    assert (forbidden["type"], forbidden["code"]) == ("subscription_denied", "forbidden")
    await guest_comm.disconnect()


async def test_guest_receives_own_request_updates_and_fleet():
    service = await create_service()
    driver = await create_driver("ws-guest@example.com")
    guest, token = await create_guest()
    stranger, stranger_token = await create_guest()

    comm = await connect()
    await auth(comm, "guest", token)
    assert (await subscribe(comm, topic="my_requests"))["type"] == "subscribed"
    assert (await subscribe(comm, topic="fleet", service_id=str(service.id), direction="a_to_b"))["type"] == "subscribed"

    stranger_comm = await connect()
    await auth(stranger_comm, "guest", stranger_token)
    await subscribe(stranger_comm, topic="my_requests")

    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    mine = await next_event(comm)
    assert (mine["type"], mine["topic"]) == ("passenger_added", "my_requests")
    assert mine["data"]["passenger_id"] == str(guest.id)

    await db(shift.start_service, driver, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])
    fleet = await next_event(comm)
    assert (fleet["type"], fleet["topic"]) == ("driver_updated", "fleet")

    await db(lifecycle.acknowledge_request, driver, req.id)
    ack = await next_event(comm)
    assert ack["type"] == "passenger_acknowledged"
    assert ack["data"]["acknowledged_driver"]["vehicle_number"] == "12-345"

    assert await stranger_comm.receive_nothing(timeout=0.5)
    await comm.disconnect()
    await stranger_comm.disconnect()


async def test_end_service_revokes_passenger_subscription():
    service = await create_service()
    driver = await create_driver("ws-revoke@example.com")
    guest, _ = await create_guest()
    comm = await driver_socket(driver, service)

    await db(shift.end_service, driver)
    revoked = await next_event(comm)
    assert (revoked["type"], revoked["topic"], revoked["reason"]) == ("subscription_revoked", "passengers", "service_ended")

    await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    assert await comm.receive_nothing(timeout=0.5)

    denied = await subscribe(comm, topic="passengers")
    assert denied["code"] == "driver_not_active"
    await comm.disconnect()


async def test_direction_change_moves_subscription_after_resubscribe():
    service = await create_service()
    driver = await create_driver("ws-move@example.com")
    guest, _ = await create_guest()
    comm = await driver_socket(driver, service, direction="a_to_b")

    await db(shift.start_service, driver, service_id=service.id, direction="b_to_a", latitude=RAMALLAH[0], longitude=RAMALLAH[1])
    assert (await next_event(comm))["type"] == "subscription_revoked"
    moved = await subscribe(comm, topic="passengers")
    assert moved["direction"] == "b_to_a"

    await db(lifecycle.wait_here, guest, service_id=service.id, direction="b_to_a", latitude=TIRA[0], longitude=TIRA[1])
    assert (await next_event(comm))["type"] == "passenger_added"
    await comm.disconnect()


async def test_invalid_token_closes_with_4401():
    comm = await connect()
    await comm.send_json_to({"action": "auth", "scheme": "bearer", "token": "garbage"})
    output = await comm.receive_output(timeout=3)
    assert output == {"type": "websocket.close", "code": 4401}


async def test_unauthenticated_subscribe_closes_and_auth_times_out():
    comm = await connect()
    await comm.send_json_to({"action": "subscribe", "topic": "fleet"})
    assert (await comm.receive_output(timeout=3))["code"] == 4401

    idle = await connect()
    output = await idle.receive_output(timeout=3)
    assert output == {"type": "websocket.close", "code": 4408}


async def test_ping_pong():
    _, token = await create_guest()
    comm = await connect()
    await auth(comm, "guest", token)
    await comm.send_json_to({"action": "ping"})
    assert (await next_event(comm))["type"] == "pong"
    await comm.disconnect()
    await asyncio.sleep(0)
