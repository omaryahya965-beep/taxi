from datetime import timedelta

import pytest
from django.contrib.gis.geos import Point
from django.db import IntegrityError, transaction
from django.utils import timezone

from passengers.models import GuestPassenger, PassengerRequest, RequestStatus

from .conftest import driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db


def test_wait_here_is_idempotent(service, guest):
    client, _ = guest
    first = wait_here(client, service)
    assert first.status_code == 201
    ids = {first.json()["id"]}
    for _ in range(9):
        again = wait_here(client, service)
        assert again.status_code == 200
        ids.add(again.json()["id"])
    assert len(ids) == 1
    assert PassengerRequest.objects.count() == 1


def test_exact_coordinates_are_stored_without_rounding(service, guest):
    client, _ = guest
    lat, lng = 31.9051234567891, 35.2034567891234
    body = wait_here(client, service, lat=lat, lng=lng).json()
    assert body["latitude"] == pytest.approx(lat, abs=1e-12)
    assert body["longitude"] == pytest.approx(lng, abs=1e-12)
    stored = PassengerRequest.objects.get(pk=body["id"]).location
    assert (stored.y, stored.x) == pytest.approx((lat, lng), abs=1e-12)


def test_refresh_updates_location_and_expiry(service, guest):
    client, _ = guest
    first = wait_here(client, service).json()
    second = wait_here(client, service, lat=31.9, lng=35.2).json()
    assert second["id"] == first["id"]
    assert second["latitude"] == pytest.approx(31.9)
    assert second["expires_at"] >= first["expires_at"]


@pytest.mark.parametrize(
    "lat,lng",
    [(91, 35), (31, 181), ("abc", 35), (0, 0), (None, 35)],
)
def test_invalid_coordinates_rejected(service, guest, lat, lng):
    client, _ = guest
    response = client.post(
        "/api/v1/passenger/wait-here/",
        {"service_id": str(service.id), "direction": "a_to_b", "latitude": lat, "longitude": lng},
        format="json",
    )
    assert response.status_code == 400
    assert response.json()["error"]["code"] in ("invalid_coordinates", "validation_error", "parse_error")


def test_non_finite_coordinates_rejected(service, guest):
    client, _ = guest
    body = f'{{"service_id": "{service.id}", "direction": "a_to_b", "latitude": NaN, "longitude": 35.2}}'
    response = client.post("/api/v1/passenger/wait-here/", body, content_type="application/json")
    assert response.status_code == 400


def test_invalid_direction_rejected(service, guest):
    client, _ = guest
    response = wait_here(client, service, direction="sideways")
    assert response.status_code == 400
    assert response.json()["error"]["code"] == "validation_error"


def test_inactive_service_rejected(service, guest):
    client, _ = guest
    service.is_active = False
    service.save()
    response = wait_here(client, service)
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "service_not_found"


def test_acknowledged_request_is_never_reset_to_waiting(service, guest, driver_user):
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    assert dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/").status_code == 200

    again = wait_here(client, service, lat=31.91, lng=35.21)
    assert again.status_code == 200
    body = again.json()
    assert body["status"] == "acknowledged"
    assert body["latitude"] != pytest.approx(31.91)  # location untouched as well


def test_other_direction_is_a_separate_request(service, guest):
    client, _ = guest
    a = wait_here(client, service, direction="a_to_b").json()
    b = wait_here(client, service, direction="b_to_a").json()
    assert a["id"] != b["id"]


def test_expired_active_row_is_replaced_by_new_request(service, guest):
    client, _ = guest
    old = wait_here(client, service).json()
    PassengerRequest.objects.filter(pk=old["id"]).update(expires_at=timezone.now() - timedelta(seconds=1))
    new = wait_here(client, service)
    assert new.status_code == 201
    assert new.json()["id"] != old["id"]
    assert PassengerRequest.objects.get(pk=old["id"]).status == RequestStatus.EXPIRED


def test_database_enforces_single_active_request(service):
    _, session = new_guest_client()
    guest = GuestPassenger.objects.get(pk=session["guest_id"])
    common = dict(passenger=guest, service=service, direction="a_to_b", location=Point(35.2, 31.9, srid=4326))
    PassengerRequest.objects.create(expires_at=timezone.now() + timedelta(minutes=5), **common)
    with pytest.raises(IntegrityError), transaction.atomic():
        PassengerRequest.objects.create(
            status=RequestStatus.ACKNOWLEDGED,
            acknowledged_at=timezone.now(),
            expires_at=timezone.now() + timedelta(minutes=5),
            **common,
        )
    # Terminal rows do not count against the constraint.
    PassengerRequest.objects.create(status=RequestStatus.CANCELLED, expires_at=timezone.now(), **common)


def test_wait_here_is_rate_limited(service, guest, settings):
    client, _ = guest
    codes = [wait_here(client, service).status_code for _ in range(14)]
    assert codes[-1] == 429
