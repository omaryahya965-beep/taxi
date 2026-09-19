"""Presence-only product surface: no driver assignment, no offers, no OSRM
routing in the normal live-map flow. See docs/CURRENT_STATE.md "Major
architectural change" for the retired dispatch subsystem this replaces.
"""

from datetime import timedelta
from unittest import mock

import pytest
from django.utils import timezone

from common import osrm
from drivers.models import Driver
from passengers.models import PassengerRequest

from .conftest import RAMALLAH, TIRA, driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db


def place(user, service, lat=RAMALLAH[0], lng=RAMALLAH[1], direction="a_to_b"):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    return client


def snapshot_ids(client):
    return {r["id"] for r in client.get("/api/v1/driver/passengers/").json()["results"]}


# --- out-of-area passenger --------------------------------------------------


def test_out_of_area_passenger_is_rejected_not_published(area_service):
    area_service.area_validation_enabled = True
    area_service.save()
    outside = new_guest_client()[0]
    response = wait_here(outside, area_service, lat=31.9400, lng=35.2400)
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "outside_service_area"
    assert not PassengerRequest.objects.exists()


# --- out-of-area driver ------------------------------------------------------


def test_driver_starting_outside_the_area_is_rejected(area_service, driver_user):
    """Same gate as the passenger side: once a service's polygon is visually
    confirmed (area_validation_enabled), starting a shift outside it fails
    outright instead of silently succeeding while invisible to everyone."""
    area_service.area_validation_enabled = True
    area_service.save()
    client = driver_client(driver_user)
    response = client.post(
        "/api/v1/driver/start-service/",
        {"service_id": str(area_service.id), "direction": "a_to_b", "latitude": 31.9400, "longitude": 35.2400},
        format="json",
    )
    assert response.status_code == 422
    assert response.json()["error"]["code"] == "outside_service_area"
    driver = Driver.objects.get(user=driver_user)
    assert not driver.is_on_shift


def test_driver_starting_outside_the_area_is_allowed_while_flag_is_off(area_service, driver_user):
    """area_validation_enabled defaults False (e.g. a brand-new line awaiting
    visual confirmation): the driver still starts, but stays invisible to
    passengers via the unconditional polygon filter on the fleet query --
    see test_driver_leaving_the_area_... below."""
    body = start_shift(driver_client(driver_user), area_service, lat=31.9400, lng=35.2400)
    assert body["status"] == "online"


# --- driver leaving the service area --------------------------------------


def test_driver_leaving_the_area_is_removed_from_the_passenger_facing_fleet(area_service, driver_user):
    inside = (31.90680, 35.19060)
    place(driver_user, area_service, *inside)
    pclient, _ = new_guest_client()
    visible = pclient.get(f"/api/v1/services/{area_service.id}/drivers/?direction=a_to_b").json()["results"]
    assert len(visible) == 1

    # Drive well outside the drawn area.
    Driver.objects.filter(user=driver_user).update(location="POINT(35.30 31.98)")
    visible = pclient.get(f"/api/v1/services/{area_service.id}/drivers/?direction=a_to_b").json()["results"]
    assert visible == []


# --- no dispatch/OSRM behavior remains --------------------------------------


def test_dispatch_app_no_longer_exists():
    """The dispatch subsystem (nearest-driver ranking, DriverOffer, manual
    claim) was removed entirely, not merely disabled. There is no
    ``dispatch`` app left to import.
    """
    with pytest.raises(ModuleNotFoundError):
        import dispatch  # noqa: F401


def test_normal_live_map_flow_never_calls_osrm(service, guest, driver_user):
    """``common.osrm.route`` -- the only remaining OSRM call site, used only
    by operator route-building tooling -- must never be invoked by ordinary
    passenger/driver operation.
    """
    owner, _ = guest
    with mock.patch.object(osrm, "route", side_effect=AssertionError("OSRM route must not be called")):
        dclient = place(driver_user, service)
        request_id = wait_here(owner, service).json()["id"]
        assert request_id in snapshot_ids(dclient)
        owner.post(f"/api/v1/passenger/request/{request_id}/cancel/")


# --- reconnect / snapshot authority -----------------------------------------


def test_rest_snapshot_is_always_authoritative_after_a_change(service, guest, driver_user):
    """Whatever the realtime layer did or didn't deliver, a fresh REST
    snapshot always reflects the current server state -- the basis for the
    client's reconnect-then-resync contract (see docs/REALTIME.md)."""
    pclient, _ = guest
    dclient = place(driver_user, service)
    request_id = wait_here(pclient, service).json()["id"]
    assert snapshot_ids(dclient) == {request_id}

    pclient.post(f"/api/v1/passenger/request/{request_id}/cancel/")
    assert snapshot_ids(dclient) == set()

    new_id = wait_here(pclient, service).json()["id"]
    assert snapshot_ids(dclient) == {new_id}


def test_expired_presence_disappears_from_a_fresh_snapshot(service, guest, driver_user):
    pclient, _ = guest
    dclient = place(driver_user, service)
    request_id = wait_here(pclient, service).json()["id"]
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    assert snapshot_ids(dclient) == set()
