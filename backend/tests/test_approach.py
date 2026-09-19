"""أنا جاي: a driver's manual "I'm heading to this passenger" signal.

Not dispatch: the request is still just WAITING/CANCELLED/EXPIRED; this is one
nullable relationship, first driver wins, one passenger per driver, cleared
whenever it stops being true. See docs/REALTIME.md.
"""

import threading
import uuid
from datetime import timedelta

import pytest
from channels.db import database_sync_to_async
from django.db import connection
from django.utils import timezone
from rest_framework_simplejwt.tokens import AccessToken

from drivers import shift
from drivers.models import Driver
from passengers import lifecycle
from passengers.models import GuestPassenger, PassengerRequest, RequestStatus

from .conftest import RAMALLAH, TIRA, driver_client, make_driver, new_guest_client, start_shift, wait_here
from .test_websocket import auth, connect, create_driver, create_service, db, subscribe

sync_db = pytest.mark.django_db


def approach(client, req_id):
    return client.post(f"/api/v1/driver/requests/{req_id}/approach/")


def cancel_approach(client, req_id):
    return client.post(f"/api/v1/driver/requests/{req_id}/cancel-approach/")


def waiting(service, direction="a_to_b"):
    client, _ = new_guest_client()
    response = wait_here(client, service, direction)
    assert response.status_code in (200, 201), response.content
    return client, response.json()["id"]


def stored(req_id):
    return PassengerRequest.objects.get(pk=req_id)


# --- validity rules ----------------------------------------------------------


@sync_db
def test_valid_driver_can_approach_a_waiting_passenger(service, driver_user):
    _, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    response = approach(d, req_id)
    assert response.status_code == 200, response.content
    body = response.json()
    assert body["approaching_driver_id"] == str(Driver.objects.get(user=driver_user).id)
    assert body["approaching_at"] is not None
    assert body["status"] == "waiting"  # not a lifecycle state
    assert stored(req_id).approaching_driver.user == driver_user


@sync_db
def test_wrong_service_and_wrong_direction_are_rejected(service, other_service, driver_user):
    _, other_service_req = waiting(other_service)
    _, opposite_req = waiting(service, "b_to_a")
    d = driver_client(driver_user)
    start_shift(d, service, "a_to_b")
    for req_id in (other_service_req, opposite_req):
        response = approach(d, req_id)
        assert response.status_code == 404
        assert response.json()["error"]["code"] == "request_not_found"
        assert stored(req_id).approaching_driver_id is None


@sync_db
def test_off_shift_driver_is_rejected(service, driver_user):
    _, req_id = waiting(service)
    response = approach(driver_client(driver_user), req_id)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "driver_not_active"


@sync_db
def test_driver_with_stale_gps_is_rejected(service, driver_user):
    _, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    Driver.objects.filter(user=driver_user).update(last_seen=timezone.now() - timedelta(minutes=5))
    response = approach(d, req_id)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "driver_location_stale"


@sync_db
def test_driver_outside_the_service_area_is_rejected(area_service, driver_user):
    area_service.area_validation_enabled = True
    area_service.save()
    _, req_id = waiting(area_service, )
    d = driver_client(driver_user)
    start_shift(d, area_service, lat=31.9050, lng=35.1990)
    Driver.objects.filter(user=driver_user).update(location="POINT(35.30 31.98)")
    response = approach(d, req_id)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "outside_service_area"


@sync_db
def test_cancelled_or_expired_passenger_cannot_be_approached(service, driver_user):
    p, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    p.post(f"/api/v1/passenger/request/{req_id}/cancel/")
    assert approach(d, req_id).status_code == 409

    _, req2 = waiting(service)
    PassengerRequest.objects.filter(pk=req2).update(expires_at=timezone.now() - timedelta(seconds=1))
    response = approach(d, req2)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "request_expired"


# --- one driver per passenger / one passenger per driver ---------------------


@sync_db
def test_passenger_already_claimed_is_rejected_with_conflict(service, driver_user, driver_user_b):
    _, req_id = waiting(service)
    a, b = driver_client(driver_user), driver_client(driver_user_b)
    start_shift(a, service)
    start_shift(b, service)
    assert approach(a, req_id).status_code == 200
    response = approach(b, req_id)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "request_already_approached"
    assert response.json()["error"]["message"] == "هناك سائق آخر متجه لهذا الراكب"
    assert stored(req_id).approaching_driver.user == driver_user
    # Owner retry is idempotent, not an error.
    assert approach(a, req_id).status_code == 200


@sync_db
def test_driver_can_approach_only_one_passenger_at_a_time(service, driver_user):
    _, first = waiting(service)
    _, second = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    assert approach(d, first).status_code == 200
    response = approach(d, second)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "driver_already_approaching"
    assert stored(second).approaching_driver_id is None
    # After releasing the first, the second becomes possible.
    assert cancel_approach(d, first).status_code == 200
    assert approach(d, second).status_code == 200


@pytest.mark.django_db(transaction=True)
def test_two_drivers_racing_for_one_passenger_exactly_one_wins(service):
    a_user = make_driver(email="race-a@example.com", vehicle="A")
    b_user = make_driver(email="race-b@example.com", vehicle="B")
    _, req_id = waiting(service)
    clients = [driver_client(a_user), driver_client(b_user)]
    for c in clients:
        start_shift(c, service)

    barrier = threading.Barrier(2)
    results = []

    def go(client):
        try:
            barrier.wait()
            results.append(approach(client, req_id).status_code)
        finally:
            connection.close()

    threads = [threading.Thread(target=go, args=(c,)) for c in clients]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    assert sorted(results) == [200, 409]
    req = stored(req_id)
    assert req.approaching_driver_id is not None
    assert PassengerRequest.objects.filter(approaching_driver__isnull=False).count() == 1


@pytest.mark.django_db(transaction=True)
def test_one_driver_racing_for_two_passengers_claims_exactly_one(service):
    user = make_driver(email="race-c@example.com", vehicle="C")
    _, r1 = waiting(service)
    _, r2 = waiting(service)
    client = driver_client(user)
    start_shift(client, service)
    barrier = threading.Barrier(2)
    results = []

    def go(req_id):
        try:
            barrier.wait()
            results.append(approach(driver_client(user), req_id).status_code)
        finally:
            connection.close()

    threads = [threading.Thread(target=go, args=(r,)) for r in (r1, r2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    assert sorted(results) == [200, 409]
    assert PassengerRequest.objects.filter(approaching_driver__isnull=False).count() == 1


# --- cancel approach -----------------------------------------------------------


@sync_db
def test_owner_can_cancel_approach_and_non_owner_cannot(service, driver_user, driver_user_b):
    _, req_id = waiting(service)
    a, b = driver_client(driver_user), driver_client(driver_user_b)
    start_shift(a, service)
    start_shift(b, service)
    approach(a, req_id)

    denied = cancel_approach(b, req_id)
    assert denied.status_code == 403
    assert denied.json()["error"]["code"] == "not_approaching_driver"
    assert stored(req_id).approaching_driver_id is not None

    assert cancel_approach(a, req_id).status_code == 200
    req = stored(req_id)
    assert req.approaching_driver_id is None and req.approaching_at is None
    assert approach(b, req_id).status_code == 200  # released -> another driver may claim


# --- automatic cleanup ---------------------------------------------------------


@sync_db
def test_passenger_cancel_clears_the_claim(service, driver_user):
    p, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    approach(d, req_id)
    assert p.post(f"/api/v1/passenger/request/{req_id}/cancel/").status_code == 200
    req = stored(req_id)
    assert req.status == RequestStatus.CANCELLED
    assert req.approaching_driver_id is None and req.approaching_at is None


@sync_db
def test_passenger_expiry_clears_the_claim(service, driver_user):
    _, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    approach(d, req_id)
    PassengerRequest.objects.filter(pk=req_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    assert lifecycle.expire_due_requests() == 1
    req = stored(req_id)
    assert req.status == RequestStatus.EXPIRED
    assert req.approaching_driver_id is None


@sync_db
def test_end_service_clears_the_claim(service, driver_user):
    _, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    approach(d, req_id)
    assert d.post("/api/v1/driver/end-service/").status_code == 200
    assert stored(req_id).approaching_driver_id is None
    assert stored(req_id).status == RequestStatus.WAITING  # passenger keeps waiting


@sync_db
def test_changing_partition_clears_the_claim(service, driver_user):
    _, req_id = waiting(service, "a_to_b")
    d = driver_client(driver_user)
    start_shift(d, service, "a_to_b")
    approach(d, req_id)
    start_shift(d, service, "b_to_a")  # driver moves to the other direction
    assert stored(req_id).approaching_driver_id is None


@sync_db
def test_stale_sweep_clears_the_claim(service, driver_user):
    _, req_id = waiting(service)
    d = driver_client(driver_user)
    start_shift(d, service)
    approach(d, req_id)
    Driver.objects.filter(user=driver_user).update(last_seen=timezone.now() - timedelta(hours=1))
    assert shift.mark_stale_drivers_offline() == 1
    assert stored(req_id).approaching_driver_id is None


@sync_db
def test_driver_leaving_the_area_clears_the_claim_without_the_scheduler(area_service, driver_user):
    _, req_id = waiting(area_service)
    d = driver_client(driver_user)
    start_shift(d, area_service, lat=31.9050, lng=35.1990)
    assert approach(d, req_id).status_code == 200
    # The driver's next reported position is well outside the drawn area.
    response = d.post("/api/v1/driver/location/", {"latitude": 31.98, "longitude": 35.30}, format="json")
    assert response.status_code == 200
    assert stored(req_id).approaching_driver_id is None


# --- realtime -----------------------------------------------------------------

rt = pytest.mark.django_db(transaction=True)


async def _driver_socket(user, service):
    comm = await connect()
    assert (await auth(comm, "bearer", str(AccessToken.for_user(user))))["type"] == "auth_ok"
    await db(shift.start_service, user, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])
    assert (await subscribe(comm, topic="passengers"))["type"] == "subscribed"
    return comm


async def _guest_socket(token):
    comm = await connect()
    assert (await auth(comm, "guest", token))["type"] == "auth_ok"
    assert (await subscribe(comm, topic="my_requests"))["type"] == "subscribed"
    return comm


async def _drain(comm, count, timeout=1):
    return [await comm.receive_json_from(timeout=timeout) for _ in range(count)]


@pytest.mark.asyncio
@rt
async def test_approach_reaches_passenger_and_other_drivers_immediately_without_a_snapshot():
    service = await create_service()
    a = await create_driver("rt-a@example.com")
    b = await create_driver("rt-b@example.com")
    guest, token = await database_sync_to_async(GuestPassenger.create_with_token)(uuid.uuid4())
    sock_a, sock_b = await _driver_socket(a, service), await _driver_socket(b, service)
    sock_p = await _guest_socket(token)

    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    await _drain(sock_p, 1)
    await _drain(sock_a, 2)
    await _drain(sock_b, 2)  # partition-wide + per-driver enrichment

    await db(lifecycle.approach_request, a, req.id)
    driver_a_id = str((await db(lambda: Driver.objects.get(user=a).id)))

    # Passenger: one event, render-ready, no REST fetch needed.
    ev = await sock_p.receive_json_from(timeout=1)
    assert ev["type"] == "passenger_updated" and ev["reason"] == "driver_approaching"
    assert ev["data"]["approaching_driver_id"] == driver_a_id
    assert ev["data"]["approaching_at"] is not None

    # Other driver B sees the passenger as already approached (both the
    # partition-wide event and its targeted enrichment carry it).
    for event in await _drain(sock_b, 2):
        assert event["type"] == "passenger_updated"
        assert event["data"]["approaching_driver_id"] == driver_a_id
        assert event["data"]["id"] == str(req.id)
    # ...and the claiming driver's own stream too.
    for event in await _drain(sock_a, 2):
        assert event["data"]["approaching_driver_id"] == driver_a_id

    # Releasing it is just as immediate and returns everyone to "waiting".
    await db(lifecycle.cancel_approach, a, req.id)
    released = await sock_p.receive_json_from(timeout=1)
    assert released["data"]["approaching_driver_id"] is None
    assert released["reason"] == "approach_cancelled"
    for s in (sock_a, sock_b, sock_p):
        await s.disconnect()


@pytest.mark.asyncio
@rt
async def test_end_service_and_passenger_cancel_publish_the_release():
    service = await create_service()
    a = await create_driver("rt-end@example.com")
    guest, token = await database_sync_to_async(GuestPassenger.create_with_token)(uuid.uuid4())
    sock_a = await _driver_socket(a, service)
    sock_p = await _guest_socket(token)
    req, _ = await db(lifecycle.wait_here, guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    await _drain(sock_p, 1)
    await _drain(sock_a, 2)
    await db(lifecycle.approach_request, a, req.id)
    await _drain(sock_p, 1)
    await _drain(sock_a, 2)

    await db(shift.end_service, a)
    ev = await sock_p.receive_json_from(timeout=1)
    assert ev["type"] == "passenger_updated" and ev["reason"] == "service_ended"
    assert ev["data"]["approaching_driver_id"] is None
    await sock_p.disconnect()
    await sock_a.disconnect()
