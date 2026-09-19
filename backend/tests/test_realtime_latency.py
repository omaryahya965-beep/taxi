"""Explicit user actions must publish their realtime event immediately after
the authoritative DB commit -- never waiting on the scheduler, a GPS
heartbeat, or a later snapshot. See docs/REALTIME.md and docs/ARCHITECTURE.md.

These tests exercise the real WebSocket protocol end-to-end (no mocking of
the publish path) so a regression that reintroduces a delay -- e.g. batching
events, or only updating on the next heartbeat -- is caught here rather than
only in a manual latency check.
"""

import uuid

import pytest
from channels.db import database_sync_to_async
from rest_framework_simplejwt.tokens import AccessToken

from drivers import shift
from passengers import lifecycle
from passengers.models import GuestPassenger

from .conftest import RAMALLAH, TIRA
from .test_websocket import auth, connect, create_driver, create_service, db, subscribe

pytestmark = [pytest.mark.django_db(transaction=True), pytest.mark.asyncio]


async def fleet_socket(service_id, direction="a_to_b"):
    comm = await connect()
    _, token = await database_sync_to_async(GuestPassenger.create_with_token)(uuid.uuid4())
    assert (await auth(comm, "guest", token))["type"] == "auth_ok"
    reply = await subscribe(comm, topic="fleet", service_id=str(service_id), direction=direction)
    assert reply["type"] == "subscribed", reply
    return comm


async def test_start_service_publishes_driver_updated_immediately_no_scheduler_needed():
    """A driver pressing "ابدأ السيرفس" must appear on a watching fleet
    socket without any scheduler tick or GPS heartbeat -- the event is
    published synchronously after the start_service transaction commits.
    """
    service = await create_service()
    driver = await create_driver("latency-driver@example.com")
    watcher = await fleet_socket(service.id)

    await db(
        shift.start_service,
        driver,
        service_id=service.id,
        direction="a_to_b",
        latitude=RAMALLAH[0],
        longitude=RAMALLAH[1],
    )
    event = await watcher.receive_json_from(timeout=1)
    assert event["type"] == "driver_updated"
    assert event["service_id"] == str(service.id)
    assert event["direction"] == "a_to_b"
    await watcher.disconnect()


async def test_end_service_publishes_driver_removed_immediately():
    service = await create_service()
    driver = await create_driver("latency-end@example.com")
    watcher = await fleet_socket(service.id)

    await db(
        shift.start_service,
        driver,
        service_id=service.id,
        direction="a_to_b",
        latitude=RAMALLAH[0],
        longitude=RAMALLAH[1],
    )
    await watcher.receive_json_from(timeout=1)  # driver_updated from start

    await db(shift.end_service, driver)
    removed = await watcher.receive_json_from(timeout=1)
    assert removed["type"] == "driver_removed"
    assert removed["reason"] == "service_ended"
    await watcher.disconnect()


async def test_location_update_publishes_driver_updated_immediately_no_heartbeat_needed():
    """A meaningful location update reaches watchers the same tick it is
    accepted -- it never waits for the periodic heartbeat timer."""
    service = await create_service()
    driver = await create_driver("latency-move@example.com")
    watcher = await fleet_socket(service.id)

    await db(
        shift.start_service,
        driver,
        service_id=service.id,
        direction="a_to_b",
        latitude=RAMALLAH[0],
        longitude=RAMALLAH[1],
    )
    await watcher.receive_json_from(timeout=1)  # driver_updated from start

    await db(shift.update_location, driver, latitude=RAMALLAH[0] + 0.001, longitude=RAMALLAH[1] + 0.001)
    moved = await watcher.receive_json_from(timeout=1)
    assert moved["type"] == "driver_updated"
    assert moved["data"]["latitude"] == pytest.approx(RAMALLAH[0] + 0.001)
    await watcher.disconnect()


async def test_wait_here_publishes_passenger_added_immediately():
    service = await create_service()
    driver = await create_driver("latency-wait@example.com")
    guest, _ = await database_sync_to_async(GuestPassenger.create_with_token)(uuid.uuid4())
    comm = await connect()
    assert (await auth(comm, "bearer", str(AccessToken.for_user(driver))))["type"] == "auth_ok"
    await db(shift.start_service, driver, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])
    assert (await subscribe(comm, topic="passengers"))["type"] == "subscribed"

    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    event = await comm.receive_json_from(timeout=1)
    assert event["type"] == "passenger_added"
    assert event["data"]["id"] == str(req.id)
    await comm.disconnect()


async def test_cancel_publishes_passenger_removed_immediately():
    service = await create_service()
    driver = await create_driver("latency-cancel@example.com")
    guest, _ = await database_sync_to_async(GuestPassenger.create_with_token)(uuid.uuid4())
    comm = await connect()
    assert (await auth(comm, "bearer", str(AccessToken.for_user(driver))))["type"] == "auth_ok"
    await db(shift.start_service, driver, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])
    assert (await subscribe(comm, topic="passengers"))["type"] == "subscribed"

    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    await comm.receive_json_from(timeout=1)  # passenger_added (partition-wide)
    await comm.receive_json_from(timeout=1)  # passenger_added (eligible-driver enrichment)

    await db(lifecycle.cancel_request, guest, req.id)
    removed = await comm.receive_json_from(timeout=1)
    assert removed["type"] == "passenger_removed"
    assert removed["reason"] == "cancelled"
    await comm.disconnect()


async def test_unrelated_fleet_group_receives_nothing():
    """A driver starting service in service A / direction a_to_b must not
    leak an event to a watcher scoped to a different service or direction."""
    service_a = await create_service()
    service_b = await create_service()
    driver = await create_driver("latency-scope@example.com")

    other_service_watcher = await fleet_socket(service_b.id, direction="a_to_b")
    other_direction_watcher = await fleet_socket(service_a.id, direction="b_to_a")
    matching_watcher = await fleet_socket(service_a.id, direction="a_to_b")

    await db(
        shift.start_service,
        driver,
        service_id=service_a.id,
        direction="a_to_b",
        latitude=RAMALLAH[0],
        longitude=RAMALLAH[1],
    )

    event = await matching_watcher.receive_json_from(timeout=1)
    assert event["type"] == "driver_updated"
    assert await other_service_watcher.receive_nothing(timeout=0.5)
    assert await other_direction_watcher.receive_nothing(timeout=0.5)

    await matching_watcher.disconnect()
    await other_service_watcher.disconnect()
    await other_direction_watcher.disconnect()


async def test_start_event_is_render_ready_without_any_followup_request_or_heartbeat():
    """The very first driver_updated already carries everything the marker
    needs (id, exact position, status, seats, last_seen), so the passenger map
    can draw it from that one event -- no REST call, no later GPS tick."""
    service = await create_service()
    driver = await create_driver("render-ready@example.com")
    watcher = await fleet_socket(service.id)

    await db(
        shift.start_service,
        driver,
        service_id=service.id,
        direction="a_to_b",
        latitude=RAMALLAH[0],
        longitude=RAMALLAH[1],
    )
    event = await watcher.receive_json_from(timeout=1)
    data = event["data"]
    assert event["type"] == "driver_updated"
    for field in ("id", "latitude", "longitude", "status", "available_seats", "last_seen", "updated_at"):
        assert data.get(field) is not None, field
    assert data["latitude"] == pytest.approx(RAMALLAH[0])
    assert data["longitude"] == pytest.approx(RAMALLAH[1])
    assert "action_id" not in event  # debug correlation is off by default
    await watcher.disconnect()


async def test_end_service_needs_no_location_and_publishes_removal():
    service = await create_service()
    driver = await create_driver("end-no-gps@example.com")
    await db(
        shift.start_service, driver, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1]
    )
    watcher = await fleet_socket(service.id)

    await db(shift.end_service, driver)  # signature takes no coordinates at all
    event = await watcher.receive_json_from(timeout=1)
    assert event["type"] == "driver_removed"
    assert event["reason"] == "service_ended"
    await watcher.disconnect()
