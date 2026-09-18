"""Presence-only product surface: no driver assignment, no offers, no OSRM
routing in the normal live-map flow. See docs/DISPATCH.md for the retired
dispatch subsystem this replaces, and docs/CURRENT_STATE.md for the current
architecture summary.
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


def test_wait_here_never_creates_a_dispatch_offer(service, guest):
    from dispatch.models import DriverOffer

    owner, _ = guest
    wait_here(owner, service)
    assert DriverOffer.objects.count() == 0


def test_normal_live_map_flow_never_calls_osrm(service, guest, driver_user):
    """The autouse ``_osrm_offline_by_default`` fixture already makes
    ``osrm.table`` raise; this additionally proves ``osrm.route`` (the other
    OSRM call site, used only by operator route-building tooling) is never
    invoked by ordinary passenger/driver operation either.
    """
    owner, _ = guest
    with mock.patch.object(osrm, "route", side_effect=AssertionError("OSRM route must not be called")), \
         mock.patch.object(osrm, "table", side_effect=AssertionError("OSRM table must not be called")):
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
