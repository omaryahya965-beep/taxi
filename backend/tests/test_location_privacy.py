"""A waiting passenger's exact point must reach only drivers eligible to
operate in their partition (same service/direction, on shift, inside the
service area) -- never a driver outside that partition. There is no
per-driver ownership: every eligible driver sees the same real point. Their
own device always sees it too (it is their own submitted point).
"""

import uuid
from unittest import mock

import pytest
from channels.db import database_sync_to_async
from channels.testing import WebsocketCommunicator
from rest_framework_simplejwt.tokens import AccessToken

from config.asgi import application
from drivers import shift
from drivers.models import Driver

from .conftest import TIRA, driver_client, make_driver, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

NEAR = (31.90680, 35.19060)
FAR = (31.91200, 35.19900)


def place(user, service, lat, lng, direction="a_to_b", seats=7):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    Driver.objects.filter(user=user).update(available_seats=seats)
    return client


def test_every_eligible_driver_sees_the_full_coordinates(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    passenger, _ = new_guest_client()
    wait_here(passenger, service)

    for client in (client_a, client_b):
        body = client.get("/api/v1/driver/passengers/").json()
        (row,) = body["results"]
        assert row["latitude"] == pytest.approx(TIRA[0])
        assert row["longitude"] == pytest.approx(TIRA[1])


def test_out_of_partition_driver_never_sees_the_row_at_all(service, other_service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR, direction="a_to_b")
    opposite_direction_client = place(driver_user_b, service, *NEAR, direction="b_to_a")
    passenger, _ = new_guest_client()
    request_id = wait_here(passenger, service).json()["id"]

    ids = {r["id"] for r in opposite_direction_client.get("/api/v1/driver/passengers/").json()["results"]}
    assert request_id not in ids


def test_passenger_always_sees_their_own_exact_location(service, driver_user):
    place(driver_user, service, *NEAR)
    passenger, _ = new_guest_client()

    created = wait_here(passenger, service).json()
    current = passenger.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()["request"]

    assert created["latitude"] == pytest.approx(TIRA[0])
    assert current["latitude"] == pytest.approx(TIRA[0])


def test_location_refresh_notifies_every_eligible_driver(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    passenger, _ = new_guest_client()
    wait_here(passenger, service)

    with mock.patch("passengers.lifecycle.publish_event") as published:
        wait_here(passenger, service, lat=31.9070, lng=35.1910)

    targeted_events = [
        c for c in published.call_args_list
        if c.kwargs.get("event_type") == "passenger_updated" and c.args[0].startswith("user_")
    ]
    assert len(targeted_events) == 2
    for event in targeted_events:
        assert event.kwargs["data"]["latitude"] == pytest.approx(31.9070)


# --- driver fleet visibility: realtime must match the polygon, not just REST -


async def _connect_and_auth(user):
    comm = WebsocketCommunicator(
        application, "/ws/v1/realtime/", headers=[(b"host", b"localhost"), (b"origin", b"http://localhost")]
    )
    connected, _ = await comm.connect()
    assert connected
    await comm.send_json_to({"action": "auth", "scheme": "bearer", "token": str(AccessToken.for_user(user))})
    reply = await comm.receive_json_from(timeout=3)
    assert reply["type"] == "auth_ok"
    return comm


@database_sync_to_async
def _create_service_with_area():
    from django.contrib.gis.geos import LineString, MultiLineString

    from services.models import Service

    svc = Service.objects.create(
        slug=f"privacy-{uuid.uuid4().hex[:6]}", name_ar="مسار", start_name="أ", end_name="ب"
    )
    svc.route_geom = LineString((35.190, 31.9050), (35.204, 31.9050), srid=4326)
    svc.service_area_geom = MultiLineString(
        LineString((35.1905, 31.9045), (35.1925, 31.9080), srid=4326), srid=4326
    )
    svc.service_area_width_m = 300
    svc.save()
    return svc


@database_sync_to_async
def _make_driver(email):
    return make_driver(email=email)


@database_sync_to_async
def _db(fn, *args, **kwargs):
    return fn(*args, **kwargs)


@pytest.mark.django_db(transaction=True)
@pytest.mark.asyncio
async def test_fleet_broadcast_hides_a_driver_who_is_outside_the_area():
    service = await _create_service_with_area()
    watcher = await _make_driver("fleet-watcher@example.com")
    moving = await _make_driver("fleet-mover@example.com")

    watcher_comm = await _connect_and_auth(watcher)
    await watcher_comm.send_json_to(
        {"action": "subscribe", "topic": "fleet", "service_id": str(service.id), "direction": "a_to_b"}
    )
    reply = await watcher_comm.receive_json_from(timeout=3)
    assert reply["type"] == "subscribed"

    # Inside the drawn area: a normal driver_updated broadcast.
    await _db(shift.start_service, moving, service_id=service.id, direction="a_to_b", latitude=31.9060, longitude=35.1910)
    inside_event = await watcher_comm.receive_json_from(timeout=3)
    assert inside_event["type"] == "driver_updated"

    # Drives well outside the drawn area: must read as removed, not updated.
    await _db(shift.update_location, moving, latitude=31.9800, longitude=35.3000)
    outside_event = await watcher_comm.receive_json_from(timeout=3)
    assert outside_event["type"] == "driver_removed"
    assert outside_event["reason"] == "outside_area"

    await watcher_comm.disconnect()
