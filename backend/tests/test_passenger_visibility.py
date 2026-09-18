"""Waiting-passenger map visibility, decoupled from offer exclusivity.

Every eligible driver in the partition (same service, same direction, on
shift, physically inside the service area) sees a WAITING passenger's exact
marker -- only the driver holding the active offer may ever act on them. This
is enforced entirely server-side: the shared partition WebSocket group cannot
vary its payload per member, so the real point goes out as individual
targeted events to each eligible driver (see
``passengers.lifecycle._broadcast_waiting_location``); the REST snapshot
applies the identical rule per viewer.
"""

from unittest import mock

import pytest
from django.contrib.gis.geos import Point

from common import osrm
from dispatch import service as dispatch
from dispatch.models import DriverOffer, OfferStatus
from drivers.models import Driver

from .conftest import RAMALLAH, TIRA, driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

NEAR = (31.90680, 35.19060)
FAR = (31.91200, 35.19900)


def place(user, service, lat, lng, direction="a_to_b", seats=7):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    Driver.objects.filter(user=user).update(available_seats=seats)
    return client


def make_waiting_request(service, lat=TIRA[0], lng=TIRA[1]):
    passenger, _ = new_guest_client()
    response = wait_here(passenger, service, lat=lat, lng=lng)
    assert response.status_code in (200, 201), response.content
    return passenger, response.json()["id"]


def snapshot_row(client, request_id):
    body = client.get("/api/v1/driver/passengers/").json()
    rows = [r for r in body["results"] if r["id"] == request_id]
    return rows[0] if rows else None


def pending_offer(request_id):
    return DriverOffer.objects.filter(request_id=request_id, status=OfferStatus.PENDING).first()


# --- 1 & 5: both eligible drivers see the same marker while WAITING -----------


def test_two_eligible_drivers_both_see_the_same_waiting_marker(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)

    _, request_id = make_waiting_request(service)

    row_a = snapshot_row(client_a, request_id)
    row_b = snapshot_row(client_b, request_id)
    assert row_a is not None and row_b is not None
    assert row_a["latitude"] == pytest.approx(TIRA[0])
    assert row_a["longitude"] == pytest.approx(TIRA[1])
    assert row_b["latitude"] == pytest.approx(TIRA[0])
    assert row_b["longitude"] == pytest.approx(TIRA[1])
    # Marker visibility says nothing about who may act on it.
    assert row_a["has_pending_offer"] is True
    assert row_b["has_pending_offer"] is True


def test_marker_stays_visible_to_both_for_as_long_as_the_request_is_waiting(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)

    # Re-fetch repeatedly, as a client polling / resyncing after reconnect would.
    for _ in range(3):
        assert snapshot_row(client_a, request_id)["latitude"] is not None
        assert snapshot_row(client_b, request_id)["latitude"] is not None


def test_realtime_broadcasts_the_real_point_to_every_eligible_driver_individually(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)

    with mock.patch("passengers.lifecycle.publish_event") as published:
        make_waiting_request(service)

    user_group_calls = [c for c in published.call_args_list if c.args[0].startswith("user_")]
    targeted_with_location = [
        c for c in user_group_calls
        if c.kwargs.get("event_type") == "passenger_added" and c.kwargs["data"].get("latitude") is not None
    ]
    # One targeted, location-bearing event per eligible driver (offer holder's
    # own passenger_offer event is separate and not counted here).
    assert len(targeted_with_location) == 2

    partition_calls = [
        c for c in published.call_args_list
        if not c.args[0].startswith("user_") and not c.args[0].startswith("guest_")
    ]
    added = [c for c in partition_calls if c.kwargs.get("event_type") == "passenger_added"]
    assert len(added) == 1
    assert added[0].kwargs["data"]["latitude"] is None, "the shared partition broadcast must never carry a location"


# --- 2 & 3: only the offer holder gets action controls -------------------------


def test_only_the_offer_holder_is_marked_actionable_the_other_sees_the_marker_only(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)

    offer = pending_offer(request_id)
    holder_client = client_a if str(offer.driver.user_id) == str(driver_user.id) else client_b
    other_client = client_b if holder_client is client_a else client_a

    holder_row = snapshot_row(holder_client, request_id)
    other_row = snapshot_row(other_client, request_id)

    # Both see exactly where the passenger is.
    assert holder_row["latitude"] is not None
    assert other_row["latitude"] is not None
    # GET /driver/offer/ is the actionability signal, and it is exclusive.
    assert holder_client.get("/api/v1/driver/offer/").json()["offer"]["request_id"] == request_id
    assert other_client.get("/api/v1/driver/offer/").json()["offer"] is None


def test_non_offer_driver_cannot_acknowledge_despite_seeing_the_marker(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)

    offer = pending_offer(request_id)
    other_client = client_b if str(offer.driver.user_id) == str(driver_user.id) else client_a

    # The non-holder still sees the marker...
    assert snapshot_row(other_client, request_id)["latitude"] is not None
    # ...but the server refuses the action regardless.
    response = other_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_offered"


# --- 4: offer timeout hands controls from A to B, marker never moves ----------


def test_offer_timeout_moves_controls_but_not_marker_visibility(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    first_holder_client = client_a if str(first.driver.user_id) == str(driver_user.id) else client_b
    other_client = client_b if first_holder_client is client_a else client_a

    # Both already see the marker before any timeout.
    assert snapshot_row(first_holder_client, request_id)["latitude"] is not None
    assert snapshot_row(other_client, request_id)["latitude"] is not None

    from django.utils import timezone
    from datetime import timedelta

    DriverOffer.objects.filter(pk=first.pk).update(expires_at=timezone.now() - timedelta(seconds=1))
    assert dispatch.expire_due_offers() == 1

    second = pending_offer(request_id)
    assert second is not None and second.driver_id != first.driver_id

    # Controls moved...
    assert other_client.get("/api/v1/driver/offer/").json()["offer"]["request_id"] == request_id
    assert first_holder_client.get("/api/v1/driver/offer/").json()["offer"] is None
    # ...but the marker is still visible to both, throughout.
    assert snapshot_row(first_holder_client, request_id)["latitude"] is not None
    assert snapshot_row(other_client, request_id)["latitude"] is not None
    # The driver who lost the automatic offer can still manually claim it
    # (a deliberate product change -- see docs/DISPATCH.md "Manual claim" and
    # tests/test_manual_claim.py for the full matrix), which also revokes the
    # second driver's now-live offer.
    response = first_holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 200
    assert other_client.get("/api/v1/driver/offer/").json()["offer"] is None


# --- 6: after acceptance, non-selected drivers stop seeing it as waiting ------


def test_after_acceptance_the_non_selected_driver_stops_seeing_it_as_waiting(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)

    offer = pending_offer(request_id)
    holder_client = client_a if str(offer.driver.user_id) == str(driver_user.id) else client_b
    other_client = client_b if holder_client is client_a else client_a

    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 200

    # The accepting driver still has it (now acknowledged).
    other_ids = {r["id"] for r in other_client.get("/api/v1/driver/passengers/").json()["results"]}
    holder_ids = {r["id"] for r in holder_client.get("/api/v1/driver/passengers/").json()["results"]}
    assert request_id in holder_ids
    # It no longer appears at all to the other driver -- not as waiting, not
    # as a location-less "someone has this" row either.
    assert request_id not in other_ids


def test_acknowledged_by_other_driver_never_reappears_after_a_fresh_snapshot(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)
    offer = pending_offer(request_id)
    holder_client = client_a if str(offer.driver.user_id) == str(driver_user.id) else client_b
    other_client = client_b if holder_client is client_a else client_a

    holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")

    # Repeated re-fetches (e.g. after a reconnect) must never reveal it.
    for _ in range(3):
        ids = {r["id"] for r in other_client.get("/api/v1/driver/passengers/").json()["results"]}
        assert request_id not in ids


# --- 7: cancel / expire removes the marker for everyone -----------------------


def test_cancel_removes_the_marker_from_every_eligible_drivers_snapshot(service, driver_user, driver_user_b):
    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    passenger, request_id = make_waiting_request(service)

    assert snapshot_row(client_a, request_id) is not None
    assert snapshot_row(client_b, request_id) is not None

    response = passenger.post(f"/api/v1/passenger/request/{request_id}/cancel/")
    assert response.status_code == 200

    assert snapshot_row(client_a, request_id) is None
    assert snapshot_row(client_b, request_id) is None


def test_expiry_removes_the_marker_from_every_eligible_drivers_snapshot(service, driver_user, driver_user_b):
    from passengers.lifecycle import expire_due_requests
    from passengers.models import PassengerRequest
    from django.utils import timezone
    from datetime import timedelta

    client_a = place(driver_user, service, *NEAR)
    client_b = place(driver_user_b, service, *FAR)
    _, request_id = make_waiting_request(service)

    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    expire_due_requests()

    assert snapshot_row(client_a, request_id) is None
    assert snapshot_row(client_b, request_id) is None


# --- 8 & 9: out-of-area / opposite-direction drivers never see the marker -----


def test_out_of_area_driver_never_sees_the_marker(area_service, driver_user, driver_user_b):
    inside_client = place(driver_user, area_service, *NEAR)
    outside_client = place(driver_user_b, area_service, 31.9400, 35.2400)  # far outside the drawn area

    _, request_id = make_waiting_request(area_service)

    assert snapshot_row(inside_client, request_id)["latitude"] is not None
    # An out-of-area driver is not "eligible" for marker visibility: the
    # passenger still counts toward their general demand awareness (the row
    # is present, e.g. for a waiting-count badge), but never with a location.
    outside_row = snapshot_row(outside_client, request_id)
    assert outside_row is not None
    assert outside_row["latitude"] is None
    assert outside_row["longitude"] is None


def test_opposite_direction_driver_never_sees_the_marker(service, driver_user, driver_user_b):
    same_dir_client = place(driver_user, service, *NEAR, direction="a_to_b")
    opposite_dir_client = place(driver_user_b, service, *NEAR, direction="b_to_a")

    _, request_id = make_waiting_request(service)

    assert snapshot_row(same_dir_client, request_id)["latitude"] is not None
    assert snapshot_row(opposite_dir_client, request_id) is None
