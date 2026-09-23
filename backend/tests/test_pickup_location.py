"""Passenger pickup-location selection (manual "meet me here" point, adjusted
from the GPS-seeded marker before confirming "أنا هون").

There is no separate backend concept of "raw GPS" vs "confirmed pickup point"
-- `wait_here` always stores exactly the one point it is given, and already
independently validates it against the service's persisted area polygon
before storing anything (see `passengers.lifecycle.wait_here`,
`services.geometry.covers_point`). This file documents that contract for the
manual-selection feature specifically: the frontend may submit a point that
differs from the device's raw GPS fix, the server treats it identically to
any other submitted point (same validation, same storage, same visibility
rules), and a manipulated/out-of-route submission is rejected regardless of
what the client believes is valid.
"""

import pytest

from passengers.models import PassengerRequest

from .conftest import RAMALLAH, driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db


def place_driver(user, service, lat=RAMALLAH[0], lng=RAMALLAH[1], direction="a_to_b"):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    return client


def test_confirmed_pickup_point_is_stored_exactly_as_submitted(service, guest):
    """The point the passenger confirms on the map -- not necessarily where
    their GPS last reported -- is what gets persisted, with no rounding or
    substitution."""
    client, _ = guest
    # A manually-dragged point, deliberately different from any "default" GPS
    # fixture coordinate used elsewhere in the suite.
    chosen_lat, chosen_lng = 31.90583, 35.19271
    body = wait_here(client, service, lat=chosen_lat, lng=chosen_lng).json()

    assert body["latitude"] == pytest.approx(chosen_lat, abs=1e-9)
    assert body["longitude"] == pytest.approx(chosen_lng, abs=1e-9)
    stored = PassengerRequest.objects.get(pk=body["id"]).location
    assert (stored.y, stored.x) == pytest.approx((chosen_lat, chosen_lng), abs=1e-9)


def test_driver_receives_the_confirmed_pickup_point(service, driver_user):
    """Whatever point the passenger confirmed is exactly what an eligible
    driver's snapshot shows -- the same read path used for a GPS-seeded
    point, since the server never distinguishes the two."""
    dclient = place_driver(driver_user, service)
    passenger, _ = new_guest_client()
    chosen_lat, chosen_lng = 31.90512, 35.19988
    wait_here(passenger, service, lat=chosen_lat, lng=chosen_lng)

    (row,) = dclient.get("/api/v1/driver/passengers/").json()["results"]
    assert row["latitude"] == pytest.approx(chosen_lat)
    assert row["longitude"] == pytest.approx(chosen_lng)


def test_confirming_again_updates_to_the_newly_chosen_point(service, guest):
    """Re-confirming (e.g. after dragging the marker again, or "استخدام
    موقعي الحالي") while still WAITING updates the stored point to the new
    one -- the same idempotent-refresh path `wait_here` already has,
    exercised here with two points that differ from each other by more than
    GPS noise, to stand for a genuine manual move rather than a jitter."""
    client, _ = guest
    first = wait_here(client, service, lat=31.9051, lng=35.1905).json()
    second = wait_here(client, service, lat=31.9070, lng=35.1920).json()

    assert second["id"] == first["id"]
    assert second["latitude"] == pytest.approx(31.9070)
    assert second["longitude"] == pytest.approx(35.1920)
    assert PassengerRequest.objects.count() == 1


def test_manipulated_out_of_route_pickup_point_is_rejected(area_service):
    """A client that ignores (or tampers with) the on-map validation and
    submits a point nowhere near the service's route/area is rejected by the
    server independently -- no row is ever created for it, regardless of
    what the frontend believed was a valid selection."""
    area_service.area_validation_enabled = True
    area_service.save()
    client, _ = new_guest_client()

    response = wait_here(client, area_service, lat=31.9400, lng=35.2400)

    assert response.status_code == 422
    assert response.json()["error"]["code"] == "outside_service_area"
    assert not PassengerRequest.objects.exists()


def test_in_route_manually_selected_point_is_accepted(area_service):
    """The counterpart to the rejection above: a point inside the service
    area -- exactly what the map's client-side polygon check is meant to
    keep the passenger within -- is accepted normally. Same coordinate
    `test_presence.py`/`test_location_privacy.py` already confirm sits inside
    this fixture's polygon."""
    area_service.area_validation_enabled = True
    area_service.save()
    client, _ = new_guest_client()
    inside_lat, inside_lng = 31.90680, 35.19060

    response = wait_here(client, area_service, lat=inside_lat, lng=inside_lng)

    assert response.status_code == 201
    assert PassengerRequest.objects.count() == 1
