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


def test_active_shift_blocks_starting_another_service(service, other_service, driver_user):
    """One line at a time, enforced by the server rather than only by the app.

    A driver live on one line must end that shift before starting another, so
    they can never appear in two services' partitions at once.
    """
    client = driver_client(driver_user)
    start_shift(client, service, "a_to_b")

    response = client.post(
        "/api/v1/driver/start-service/",
        {"service_id": str(other_service.id), "direction": "a_to_b", **dict(zip(("latitude", "longitude"), RAMALLAH))},
        format="json",
    )
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "shift_active_on_other_service"
    driver = Driver.objects.get(user=driver_user)
    assert driver.service_id == service.id

    # Changing direction within the same line is a partition move, not a
    # second shift, and stays allowed.
    assert start_shift(client, service, "b_to_a")["direction"] == "b_to_a"

    # After ending the shift the other line is free to start.
    assert client.post("/api/v1/driver/end-service/").status_code == 200
    assert start_shift(client, other_service, "a_to_b")["service_id"] == str(other_service.id)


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


def test_driver_in_other_direction_cannot_see_passenger(service, guest, driver_user):
    pclient, _ = guest
    request_id = wait_here(pclient, service, "a_to_b").json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service, "b_to_a")
    assert request_id not in snapshot_ids(dclient)


def test_both_drivers_in_partition_see_the_same_waiting_passenger(service, guest, driver_user, driver_user_b):
    pclient, _ = guest
    request_id = wait_here(pclient, service).json()["id"]
    a, b = driver_client(driver_user), driver_client(driver_user_b)
    start_shift(a, service)
    start_shift(b, service)

    assert request_id in snapshot_ids(a)
    assert request_id in snapshot_ids(b)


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


# --- explicit-action latency path (docs/REALTIME.md "Latency") ----------------


def test_start_and_end_service_query_budget(area_service, driver_user, django_assert_max_num_queries):
    """No N+1 / repeated Service loads on the critical path (the polygon is read
    from the already-loaded Service row -- no geometry queries at all)."""
    client = driver_client(driver_user)
    with django_assert_max_num_queries(12):  # auth + driver + service + save + history + savepoints
        start_shift(client, area_service, "a_to_b", lat=31.9050, lng=35.1990)
    with django_assert_max_num_queries(8):
        assert client.post("/api/v1/driver/end-service/").status_code == 200


def test_latency_tracing_is_inert_by_default():
    from common import latency

    assert latency.enabled() is False
    assert latency.current_id() is None
