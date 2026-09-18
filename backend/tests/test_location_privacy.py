"""A waiting passenger's exact point must reach only the driver currently
holding their active offer -- never the rest of the partition, whether via
the REST snapshot or the realtime broadcast. Their own device always sees it
(it is their own submitted point), and dispatch/pickup-navigation logic is
unaffected: this only governs what a *non-holding* driver is shown.
"""

import uuid
from unittest import mock

import pytest
from channels.db import database_sync_to_async
from channels.testing import WebsocketCommunicator
from rest_framework_simplejwt.tokens import AccessToken

from config.asgi import application
from dispatch.models import DriverOffer, OfferStatus
from drivers import shift
from drivers.models import Driver, DriverStatus
from passengers.models import GuestPassenger

from .conftest import RAMALLAH, TIRA, driver_client, make_driver, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

NEAR = (31.90680, 35.19060)
FAR = (31.91200, 35.19900)


def place(user, service, lat, lng, direction="a_to_b", seats=7):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    Driver.objects.filter(user=user).update(available_seats=seats)
    return client


def holder_of(request_id):
    offer = DriverOffer.objects.filter(request_id=request_id, status=OfferStatus.PENDING).select_related("driver").first()
    return offer.driver if offer else None


def test_non_holder_sees_the_marker_but_cannot_acknowledge(service, driver_user, driver_user_b):
    """Product decision: every eligible in-area driver sees a WAITING
    passenger's exact marker -- only the offer holder may act on it. See
    tests/test_passenger_visibility.py for the full visibility-vs-exclusivity
    matrix; this keeps one direct check alongside the rest of this file.
    """
    near = place(driver_user, service, *NEAR)
    far_client = place(driver_user_b, service, *FAR)
    passenger, _ = new_guest_client()
    created = wait_here(passenger, service).json()
    request_id = created["id"]

    holder = holder_of(request_id)
    other_client = far_client if str(holder.user_id) == str(driver_user.id) else near

    body = other_client.get("/api/v1/driver/passengers/").json()
    (row,) = [r for r in body["results"] if r["id"] == request_id]

    assert row["latitude"] == pytest.approx(TIRA[0])
    assert row["longitude"] == pytest.approx(TIRA[1])
    assert row["has_pending_offer"] is True

    response = other_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_offered"


def test_holder_sees_full_coordinates_in_the_snapshot(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    passenger, _ = new_guest_client()
    created = wait_here(passenger, service).json()
    request_id = created["id"]

    holder = holder_of(request_id)
    holder_client = driver_client(holder.user)

    body = holder_client.get("/api/v1/driver/passengers/").json()
    (row,) = [r for r in body["results"] if r["id"] == request_id]

    assert row["latitude"] == pytest.approx(TIRA[0])
    assert row["longitude"] == pytest.approx(TIRA[1])


def test_offer_endpoint_gives_the_holder_full_coordinates(service, driver_user):
    place(driver_user, service, *NEAR)
    passenger, _ = new_guest_client()
    created = wait_here(passenger, service).json()

    body = driver_client(driver_user).get("/api/v1/driver/offer/").json()

    assert body["request"]["latitude"] == pytest.approx(TIRA[0])
    assert body["request"]["longitude"] == pytest.approx(TIRA[1])
    assert created["id"] == body["offer"]["request_id"]


def test_acknowledge_response_reveals_location_only_to_the_accepting_driver(service, driver_user):
    place(driver_user, service, *NEAR)
    passenger, _ = new_guest_client()
    request_id = wait_here(passenger, service).json()["id"]

    response = driver_client(driver_user).post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")

    assert response.status_code == 200
    assert response.json()["latitude"] == pytest.approx(TIRA[0])


def test_after_acknowledge_other_drivers_stop_seeing_it_at_all(service, driver_user, driver_user_b):
    """Once claimed, a passenger belongs only to the accepting driver: other
    drivers don't just lose the location, the row disappears from their
    snapshot entirely (see tests/test_passenger_visibility.py)."""
    place(driver_user, service, *NEAR)
    other_client = place(driver_user_b, service, *FAR)
    passenger, _ = new_guest_client()
    request_id = wait_here(passenger, service).json()["id"]
    driver_client(driver_user).post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")

    body = other_client.get("/api/v1/driver/passengers/").json()
    ids = {r["id"] for r in body["results"]}

    assert request_id not in ids


def test_passenger_always_sees_their_own_exact_location(service, driver_user):
    place(driver_user, service, *NEAR)
    passenger, _ = new_guest_client()

    created = wait_here(passenger, service).json()
    current = passenger.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()["request"]

    assert created["latitude"] == pytest.approx(TIRA[0])
    assert current["latitude"] == pytest.approx(TIRA[0])


def test_pickup_response_reveals_location_only_to_the_picking_up_driver(service, driver_user):
    place(driver_user, service, *NEAR)
    passenger, _ = new_guest_client()
    request_id = wait_here(passenger, service).json()["id"]
    driver_client(driver_user).post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")

    response = driver_client(driver_user).post(f"/api/v1/driver/passengers/{request_id}/pickup/")

    assert response.status_code == 200
    assert response.json()["latitude"] == pytest.approx(TIRA[0])


def test_location_refresh_while_offered_notifies_only_the_holder(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    passenger, _ = new_guest_client()
    wait_here(passenger, service)

    with mock.patch("dispatch.service.publish_event") as published:
        wait_here(passenger, service, lat=31.9070, lng=35.1910)

    holder_events = [
        c for c in published.call_args_list
        if c.kwargs.get("event_type") == "passenger_updated"
        and c.args[0].startswith("user_")
    ]
    assert len(holder_events) == 1
    assert holder_events[0].kwargs["data"]["request"]["latitude"] == pytest.approx(31.9070)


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
