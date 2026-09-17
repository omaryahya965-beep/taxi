from datetime import timedelta

import pytest
from django.utils import timezone

from drivers.models import Driver, DriverLocationEvent
from passengers.models import PassengerRequest

from .conftest import RAMALLAH, driver_client, make_driver, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db


def snapshot_ids(client, **params):
    response = client.get("/api/v1/driver/passengers/", params)
    assert response.status_code == 200, response.content
    return {r["id"] for r in response.json()["results"]}


def test_start_service_sets_partition_and_status(service, driver_user):
    body = start_shift(driver_client(driver_user), service, direction="b_to_a")
    assert body["status"] == "online"
    assert body["direction"] == "b_to_a"
    assert body["service_id"] == str(service.id)
    assert body["latitude"] == pytest.approx(RAMALLAH[0])
    assert DriverLocationEvent.objects.count() == 1


def test_start_service_requires_vehicle_number(service):
    user = make_driver(email="novehicle@example.com", vehicle="")
    response = driver_client(user).post(
        "/api/v1/driver/start-service/",
        {"service_id": str(service.id), "direction": "a_to_b", "latitude": 31.9, "longitude": 35.2},
        format="json",
    )
    assert response.status_code == 400
    assert response.json()["error"]["code"] == "vehicle_required"


def test_snapshot_is_scoped_to_driver_service_and_direction(service, other_service, driver_user):
    same, _ = new_guest_client()
    opposite, _ = new_guest_client()
    elsewhere, _ = new_guest_client()
    same_id = wait_here(same, service, "a_to_b").json()["id"]
    opposite_id = wait_here(opposite, service, "b_to_a").json()["id"]
    elsewhere_id = wait_here(elsewhere, other_service, "a_to_b").json()["id"]

    client = driver_client(driver_user)
    # Off shift: nothing is visible.
    assert snapshot_ids(client) == set()

    start_shift(client, service, "a_to_b")
    ids = snapshot_ids(client)
    assert same_id in ids
    assert opposite_id not in ids
    assert elsewhere_id not in ids

    # Client-supplied partition hints are ignored; identity decides.
    assert snapshot_ids(client, service_id=str(other_service.id), direction="b_to_a") == ids


def test_driver_view_hides_passenger_identity(service, guest, driver_user):
    client, session = guest
    wait_here(client, service)
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    row = dclient.get("/api/v1/driver/passengers/").json()["results"][0]
    assert "passenger_id" not in row
    assert session["guest_id"] not in str(row)


def test_acknowledge_then_pickup(service, guest, driver_user):
    pclient, _ = guest
    request_id = wait_here(pclient, service).json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service)

    ack = dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert ack.status_code == 200
    driver = Driver.objects.get(user=driver_user)
    assert ack.json()["status"] == "acknowledged"
    assert ack.json()["acknowledged_by"] == str(driver.id)

    mine = pclient.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()["request"]
    assert mine["status"] == "acknowledged"
    assert mine["acknowledged_driver"]["vehicle_number"] == "12-345"

    # Idempotent retry by the same driver.
    assert dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/").status_code == 200

    pickup = dclient.post(f"/api/v1/driver/passengers/{request_id}/pickup/")
    assert pickup.status_code == 200
    assert pickup.json()["status"] == "picked_up"
    driver.refresh_from_db()
    assert driver.available_seats == 6

    assert pclient.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()["request"] is None
    assert request_id not in snapshot_ids(dclient)


def test_second_driver_gets_conflict_and_cannot_pick_up(service, guest, driver_user, driver_user_b):
    pclient, _ = guest
    request_id = wait_here(pclient, service).json()["id"]
    a, b = driver_client(driver_user), driver_client(driver_user_b)
    start_shift(a, service)
    start_shift(b, service)

    assert a.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/").status_code == 200
    conflict = b.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert conflict.status_code == 409
    assert conflict.json()["error"]["code"] == "already_acknowledged"

    forbidden = b.post(f"/api/v1/driver/passengers/{request_id}/pickup/")
    assert forbidden.status_code == 403
    assert forbidden.json()["error"]["code"] == "not_request_driver"


def test_pickup_requires_acknowledge_first(service, guest, driver_user):
    pclient, _ = guest
    request_id = wait_here(pclient, service).json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    response = dclient.post(f"/api/v1/driver/passengers/{request_id}/pickup/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "invalid_transition"


def test_off_shift_driver_cannot_acknowledge(service, guest, driver_user):
    pclient, _ = guest
    request_id = wait_here(pclient, service).json()["id"]
    response = driver_client(driver_user).post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "driver_not_active"


def test_driver_in_other_direction_cannot_see_or_claim(service, guest, driver_user):
    pclient, _ = guest
    request_id = wait_here(pclient, service, "a_to_b").json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service, "b_to_a")
    response = dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 404


def test_expired_request_cannot_be_acknowledged(service, guest, driver_user):
    pclient, _ = guest
    request_id = wait_here(pclient, service).json()["id"]
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    response = dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "request_expired"
    assert PassengerRequest.objects.get(pk=request_id).status == "expired"


def test_location_update_validates_and_updates(service, driver_user):
    client = driver_client(driver_user)
    off = client.post("/api/v1/driver/location/", {"latitude": 31.9, "longitude": 35.2}, format="json")
    assert off.status_code == 409
    assert off.json()["error"]["code"] == "driver_not_active"

    start_shift(client, service)
    bad = client.post("/api/v1/driver/location/", {"latitude": 95, "longitude": 35.2}, format="json")
    assert bad.status_code == 400

    ok = client.post("/api/v1/driver/location/", {"latitude": 31.9011, "longitude": 35.2022, "available_seats": 0}, format="json")
    assert ok.status_code == 200
    assert ok.json()["status"] == "busy"
    assert ok.json()["latitude"] == pytest.approx(31.9011)


def test_end_service_hides_driver_from_passengers(service, driver_user, guest):
    pclient, _ = guest
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    visible = pclient.get(f"/api/v1/services/{service.id}/drivers/?direction=a_to_b").json()["results"]
    assert len(visible) == 1
    assert pclient.get(f"/api/v1/services/{service.id}/drivers/?direction=b_to_a").json()["results"] == []

    assert dclient.post("/api/v1/driver/end-service/").json()["status"] == "offline"
    assert pclient.get(f"/api/v1/services/{service.id}/drivers/").json()["results"] == []


def test_stale_driver_is_not_visible(service, driver_user, guest):
    pclient, _ = guest
    start_shift(driver_client(driver_user), service)
    Driver.objects.update(last_seen=timezone.now() - timedelta(minutes=5))
    assert pclient.get(f"/api/v1/services/{service.id}/drivers/").json()["results"] == []
