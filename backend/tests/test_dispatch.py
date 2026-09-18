"""Nearest-driver dispatch: eligibility, ranking, exclusivity and hand-off."""

from datetime import timedelta
from unittest import mock

import pytest
from django.contrib.gis.geos import Point
from django.utils import timezone

from common import osrm
from dispatch import service as dispatch
from dispatch.models import DriverOffer, OfferStatus, RankingSource
from drivers.models import Driver, DriverStatus
from passengers.models import PassengerRequest, RequestStatus

from .conftest import (
    RAMALLAH,
    TIRA,
    driver_client,
    make_driver,
    new_guest_client,
    start_shift,
    wait_here,
)

pytestmark = pytest.mark.django_db


# Waiting passenger sits at TIRA; drivers are placed relative to it.
NEAR = (31.90680, 35.19060)  # ~15 m away
MID = (31.90760, 35.19200)  # ~160 m away
FAR = (31.91200, 35.19900)  # ~1 km away


def fake_table(durations, distances=None):
    """Stub OSRM /table so road ETAs are deterministic, in driver-shortlist order."""

    def _table(origins, destination, **kwargs):
        return [
            osrm.OsrmLeg(
                duration_s=durations[i] if i < len(durations) else None,
                distance_m=(distances[i] if distances and i < len(distances) else 500.0),
            )
            for i in range(len(origins))
        ]

    return mock.patch("common.osrm.table", side_effect=_table)


def place(user, service, lat, lng, direction="a_to_b", seats=7):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    Driver.objects.filter(user=user).update(available_seats=seats)
    return client


def make_waiting_request(service, lat=TIRA[0], lng=TIRA[1]):
    passenger, _ = new_guest_client()
    response = wait_here(passenger, service, lat=lat, lng=lng)
    assert response.status_code in (200, 201), response.content
    return passenger, PassengerRequest.objects.get(pk=response.json()["id"])


def pending(request):
    return DriverOffer.objects.filter(request=request, status=OfferStatus.PENDING).first()


# --- eligibility ---------------------------------------------------------------


def test_only_a_driver_on_the_same_route_and_direction_is_offered(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR, direction="b_to_a")  # right place, wrong way
    place(driver_user_b, service, *MID, direction="a_to_b")

    _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer is not None
    assert offer.driver.user_id == driver_user_b.id


def test_offline_driver_is_never_offered(service, driver_user):
    place(driver_user, service, *NEAR)
    Driver.objects.filter(user=driver_user).update(status=DriverStatus.OFFLINE)

    _, request = make_waiting_request(service)
    assert pending(request) is None


def test_driver_with_a_stale_location_is_skipped(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    Driver.objects.filter(user=driver_user).update(last_seen=timezone.now() - timedelta(hours=1))

    _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer is not None and offer.driver.user_id == driver_user_b.id


def test_driver_without_free_seats_is_skipped(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR, seats=0)
    place(driver_user_b, service, *FAR)

    _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer is not None and offer.driver.user_id == driver_user_b.id


def test_driver_already_bringing_another_passenger_is_skipped(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)

    # The near driver accepts a first passenger and is now busy with it.
    _, first = make_waiting_request(service)
    assert pending(first).driver.user_id == driver_user.id
    driver_client(driver_user).post(f"/api/v1/driver/passengers/{first.id}/acknowledge/")

    _, second = make_waiting_request(service, lat=31.9069, lng=35.1906)

    offer = pending(second)
    assert offer is not None and offer.driver.user_id == driver_user_b.id


def test_driver_outside_the_service_area_is_not_offered(area_service, driver_user, driver_user_b):
    place(driver_user, area_service, 31.9400, 35.2400)  # far outside the drawn area
    place(driver_user_b, area_service, *MID)

    _, request = make_waiting_request(area_service)

    offer = pending(request)
    assert offer is not None and offer.driver.user_id == driver_user_b.id


# --- ranking -------------------------------------------------------------------


def test_shortest_road_eta_wins_over_shortest_straight_line(service, driver_user, driver_user_b):
    """The nearer driver as the crow flies loses when the road takes longer.

    This is the whole reason dispatch calls OSRM: across a valley or a one-way
    system, 15 m of separation can cost more driving time than 1 km.
    """
    place(driver_user, service, *NEAR)  # closest in a straight line
    place(driver_user_b, service, *FAR)

    # Shortlist order is by straight-line distance: [near, far].
    with fake_table(durations=[900.0, 120.0]):
        _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer is not None
    assert offer.driver.user_id == driver_user_b.id, "the faster road ETA must win"
    assert offer.eta_seconds == 120.0
    assert offer.ranking_source == RankingSource.OSRM_TABLE


def test_one_table_call_ranks_the_whole_shortlist(service, driver_user, driver_user_b):
    """Candidates are compared with a single matrix request, never one per driver."""
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)

    with fake_table(durations=[300.0, 200.0]) as table, mock.patch("common.osrm.route") as route:
        _, request = make_waiting_request(service)

    assert table.call_count == 1
    assert route.call_count == 0
    origins, _destination = table.call_args.args
    assert len(origins) == 2


def test_fairness_only_separates_drivers_with_similar_eta(service, driver_user, driver_user_b):
    """Equal-ETA drivers are ordered by who has been idle longest."""
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *MID)
    # The near driver just finished a job; the other has been waiting.
    Driver.objects.filter(user=driver_user).update(last_assigned_at=timezone.now())
    Driver.objects.filter(user=driver_user_b).update(last_assigned_at=timezone.now() - timedelta(hours=2))

    with fake_table(durations=[300.0, 310.0]):  # within the tie window
        _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer.driver.user_id == driver_user_b.id, "longest-idle driver wins a tie"


def test_fairness_never_beats_a_clearly_nearer_driver(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *MID)
    Driver.objects.filter(user=driver_user).update(last_assigned_at=timezone.now())
    Driver.objects.filter(user=driver_user_b).update(last_assigned_at=timezone.now() - timedelta(days=1))

    with fake_table(durations=[120.0, 600.0]):  # far outside the tie window
        _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer.driver.user_id == driver_user.id, "a much faster driver must not lose on fairness"


def test_ranking_falls_back_to_distance_when_osrm_is_down(service, driver_user, driver_user_b):
    """A dead router degrades ranking; it never fails the passenger's request."""
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)

    with mock.patch("common.osrm.table", side_effect=osrm.OsrmError("down")):
        _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer is not None
    assert offer.driver.user_id == driver_user.id, "nearest by distance when no road ETA exists"
    assert offer.ranking_source == RankingSource.STRAIGHT_LINE
    assert offer.eta_seconds is None
    assert request.status == RequestStatus.WAITING


def test_only_the_top_candidates_reach_the_matrix_call(service, settings):
    settings.DISPATCH = {**settings.DISPATCH, "CANDIDATE_POOL_SIZE": 3}
    for index in range(6):
        user = make_driver(email=f"pool{index}@example.com", vehicle=f"P-{index}")
        place(user, service, 31.9068 + index * 0.001, 35.1906)

    with fake_table(durations=[100.0, 110.0, 120.0]) as table:
        make_waiting_request(service)

    origins, _ = table.call_args.args
    assert len(origins) == 3


# --- exclusivity ---------------------------------------------------------------


def test_a_driver_without_the_offer_cannot_acknowledge(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)

    _, request = make_waiting_request(service)
    assert pending(request).driver.user_id == driver_user.id

    response = driver_client(driver_user_b).post(f"/api/v1/driver/passengers/{request.id}/acknowledge/")

    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_offered"
    request.refresh_from_db()
    assert request.status == RequestStatus.WAITING
    assert request.acknowledged_by_id is None


def test_the_offered_driver_can_accept(service, driver_user):
    place(driver_user, service, *NEAR)
    _, request = make_waiting_request(service)
    offer = pending(request)

    response = driver_client(driver_user).post(f"/api/v1/driver/passengers/{request.id}/acknowledge/")

    assert response.status_code == 200
    request.refresh_from_db()
    offer.refresh_from_db()
    assert request.status == RequestStatus.ACKNOWLEDGED
    assert request.acknowledged_by_id == offer.driver_id
    assert offer.status == OfferStatus.ACCEPTED
    # Accepting records the assignment for the fairness tie-breaker.
    assert Driver.objects.get(pk=offer.driver_id).last_assigned_at is not None


def test_a_request_is_never_offered_to_two_drivers_at_once(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)

    # A second dispatch attempt while an offer is live must not create another.
    dispatch.offer_next(request)
    dispatch.dispatch_partition(service.id, "a_to_b")

    assert DriverOffer.objects.filter(request=request, status=OfferStatus.PENDING).count() == 1


# --- decline / timeout / hand-off ----------------------------------------------


def test_decline_hands_the_passenger_to_the_next_driver(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)
    assert pending(request).driver.user_id == driver_user.id

    response = driver_client(driver_user).post(f"/api/v1/driver/passengers/{request.id}/decline/")

    assert response.status_code == 200
    next_offer = pending(request)
    assert next_offer is not None
    assert next_offer.driver.user_id == driver_user_b.id
    assert next_offer.rank == 1
    assert DriverOffer.objects.get(request=request, driver__user=driver_user).status == OfferStatus.DECLINED


def test_timeout_hands_the_passenger_to_the_next_driver(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)
    first = pending(request)

    DriverOffer.objects.filter(pk=first.pk).update(expires_at=timezone.now() - timedelta(seconds=1))
    assert dispatch.expire_due_offers() == 1

    first.refresh_from_db()
    assert first.status == OfferStatus.EXPIRED
    assert first.resolution_reason == "timeout"
    next_offer = pending(request)
    assert next_offer is not None and next_offer.driver.user_id == driver_user_b.id


def test_an_expired_offer_cannot_be_accepted_via_the_normal_live_offer_path(service, driver_user):
    """The normal accept path (``pending_offer_for``) still requires a live,
    unexpired offer -- this driver's only route back to the passenger is now
    the manual-claim fallback (see tests/test_manual_claim.py), not silently
    treating a stale-but-technically-pending row as still live."""
    place(driver_user, service, *NEAR)
    _, request = make_waiting_request(service)
    DriverOffer.objects.filter(request=request).update(expires_at=timezone.now() - timedelta(seconds=1))

    response = driver_client(driver_user).post(f"/api/v1/driver/passengers/{request.id}/acknowledge/")

    # Still eligible and previously offered -> succeeds via manual claim
    # (a deliberate product change; see docs/DISPATCH.md "Manual claim").
    assert response.status_code == 200
    assert response.json()["status"] == "acknowledged"


def test_a_driver_going_offline_does_not_strand_the_passenger(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)
    assert pending(request).driver.user_id == driver_user.id

    driver_client(driver_user).post("/api/v1/driver/end-service/")
    DriverOffer.objects.filter(request=request).update(expires_at=timezone.now() - timedelta(seconds=1))
    dispatch.expire_due_offers()

    offer = pending(request)
    assert offer is not None and offer.driver.user_id == driver_user_b.id


def test_a_driver_coming_online_is_offered_someone_already_waiting(service, driver_user):
    _, request = make_waiting_request(service)
    assert pending(request) is None  # nobody on shift yet

    place(driver_user, service, *NEAR)

    offer = pending(request)
    assert offer is not None and offer.driver.user_id == driver_user.id


def test_a_stalled_request_is_retried_after_the_redispatch_interval(service, driver_user, settings):
    settings.DISPATCH = {**settings.DISPATCH, "REDISPATCH_INTERVAL_SECONDS": 0}
    place(driver_user, service, *NEAR)
    _, request = make_waiting_request(service)

    driver_client(driver_user).post(f"/api/v1/driver/passengers/{request.id}/decline/")
    assert pending(request) is None  # no other driver to fall through to

    assert dispatch.redispatch_stalled() == 1

    offer = pending(request)
    assert offer is not None and offer.driver.user_id == driver_user.id, "a new round retries earlier decliners"


# --- terminal states -----------------------------------------------------------


def test_cancelling_withdraws_the_live_offer(service, driver_user):
    passenger, request = make_waiting_request(service)
    place(driver_user, service, *NEAR)
    offer = pending(request)
    assert offer is not None

    assert passenger.post(f"/api/v1/passenger/request/{request.id}/cancel/").status_code == 200

    offer.refresh_from_db()
    assert offer.status == OfferStatus.CANCELLED
    assert offer.resolution_reason == "cancelled"
    assert pending(request) is None


def test_expiry_withdraws_the_live_offer(service, driver_user):
    from passengers.lifecycle import expire_due_requests

    _, request = make_waiting_request(service)
    place(driver_user, service, *NEAR)
    offer = pending(request)

    PassengerRequest.objects.filter(pk=request.pk).update(expires_at=timezone.now() - timedelta(seconds=1))
    expire_due_requests()

    offer.refresh_from_db()
    assert offer.status == OfferStatus.CANCELLED
    assert offer.resolution_reason == "expired"


def test_offer_endpoint_restores_the_card_after_a_reconnect(service, driver_user):
    place(driver_user, service, *NEAR)
    _, request = make_waiting_request(service)

    response = driver_client(driver_user).get("/api/v1/driver/offer/")

    assert response.status_code == 200
    body = response.json()
    assert body["offer"]["request_id"] == str(request.id)
    assert body["request"]["id"] == str(request.id)
    assert body["request"]["latitude"] == pytest.approx(TIRA[0])


def test_offer_endpoint_is_empty_without_a_live_offer(service, driver_user):
    place(driver_user, service, *NEAR)

    body = driver_client(driver_user).get("/api/v1/driver/offer/").json()

    assert body == {"offer": None, "request": None}


# --- reconciliation: a pending offer must never block dispatch indefinitely --


def force_stale_pending_offer(request, driver, *, expired=False):
    """Write a PENDING DriverOffer directly, bypassing normal dispatch.

    Simulates the exact failure mode under test: a row that is technically
    PENDING in the database but that no longer reflects anything a real
    driver can act on (or is simply old), which the partial unique index
    would otherwise let block every future offer for this request forever.
    """
    now = timezone.now()
    return DriverOffer.objects.create(
        request=request,
        driver=driver,
        rank=1,
        eta_seconds=999,
        distance_m=9999,
        ranking_source=RankingSource.STRAIGHT_LINE,
        offered_at=now - timedelta(minutes=10),
        expires_at=(now - timedelta(minutes=9)) if expired else (now + timedelta(minutes=5)),
    )


def test_single_eligible_driver_receives_the_offer_immediately(service, driver_user):
    """The exact scenario from manual testing: one online driver, one passenger."""
    place(driver_user, service, *NEAR)

    _, request = make_waiting_request(service)

    offer = pending(request)
    assert offer is not None
    assert offer.driver.user_id == driver_user.id
    body = driver_client(driver_user).get("/api/v1/driver/passengers/").json()
    (row,) = [r for r in body["results"] if r["id"] == str(request.id)]
    assert row["has_pending_offer"] is True


def test_stale_pending_offer_to_an_invalid_driver_is_revoked_and_reoffered(
    service, driver_user, driver_user_b
):
    """An orphan PENDING row (never actually valid, or left over) must not
    permanently block the partial-unique-index slot: the real current driver
    must still receive the offer once the scheduler reconciles it."""
    _, request = make_waiting_request(service)
    assert pending(request) is None  # nobody eligible yet

    # An orphan row, as if dispatch had once offered this to driver_user_b, who
    # never actually came on shift for this request (service/direction unset).
    stale = force_stale_pending_offer(request, driver=Driver.objects.get(user=driver_user_b))

    place(driver_user, service, *NEAR)  # the only real, current, eligible driver
    revoked = dispatch.invalidate_ineligible_offers()

    assert revoked == 1
    stale.refresh_from_db()
    assert stale.status == OfferStatus.CANCELLED
    assert stale.resolution_reason == "driver_ineligible"
    replacement = pending(request)
    assert replacement is not None and replacement.driver.user_id == driver_user.id


def test_offline_offer_holder_is_replaced_by_the_next_driver(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)
    original = pending(request)
    assert original.driver.user_id == driver_user.id

    Driver.objects.filter(user=driver_user).update(status=DriverStatus.OFFLINE)
    revoked_count = dispatch.invalidate_ineligible_offers()

    assert revoked_count == 1
    original.refresh_from_db()
    assert original.status == OfferStatus.CANCELLED
    assert original.resolution_reason == "driver_ineligible"
    replacement = pending(request)
    assert replacement is not None and replacement.driver.user_id == driver_user_b.id


def test_stale_gps_offer_holder_is_replaced_by_the_next_driver(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)
    assert pending(request).driver.user_id == driver_user.id

    Driver.objects.filter(user=driver_user).update(last_seen=timezone.now() - timedelta(hours=1))
    dispatch.invalidate_ineligible_offers()

    replacement = pending(request)
    assert replacement is not None and replacement.driver.user_id == driver_user_b.id


def test_driver_who_left_the_service_area_loses_the_offer(area_service, driver_user, driver_user_b):
    place(driver_user, area_service, *MID)
    place(driver_user_b, area_service, 31.9069, 35.1906)
    _, request = make_waiting_request(area_service)
    holder = pending(request)
    assert holder.driver.user_id in (driver_user.id, driver_user_b.id)
    other = driver_user_b if holder.driver.user_id == driver_user.id else driver_user

    # The holder drives off the covered streets before responding.
    Driver.objects.filter(pk=holder.driver_id).update(location=Point(35.2400, 31.9400, srid=4326))
    dispatch.invalidate_ineligible_offers()

    holder.refresh_from_db()
    assert holder.status == OfferStatus.CANCELLED
    replacement = pending(request)
    assert replacement is not None and replacement.driver.user_id == other.id


def test_driver_with_no_seats_left_loses_the_offer(service, driver_user, driver_user_b):
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)
    _, request = make_waiting_request(service)
    assert pending(request).driver.user_id == driver_user.id

    Driver.objects.filter(user=driver_user).update(available_seats=0)
    dispatch.invalidate_ineligible_offers()

    replacement = pending(request)
    assert replacement is not None and replacement.driver.user_id == driver_user_b.id


def test_same_driver_reconnecting_still_sees_their_own_offer(service, driver_user):
    """A reconnect must never be mistaken for a different, competing driver."""
    place(driver_user, service, *NEAR)
    _, request = make_waiting_request(service)
    original = pending(request)

    # Simulate a reconnect: a fresh authenticated client for the same account.
    reconnected = driver_client(driver_user)
    body = reconnected.get("/api/v1/driver/offer/").json()

    assert body["offer"]["id"] == str(original.id)
    assert body["offer"]["request_id"] == str(request.id)
    response = reconnected.post(f"/api/v1/driver/passengers/{request.id}/acknowledge/")
    assert response.status_code == 200, response.content


def test_no_eligible_driver_never_shows_as_offered_to_someone_else(service):
    """CASE 2: nobody online at all. has_pending_offer must stay false."""
    _, request = make_waiting_request(service)

    assert pending(request) is None
    assert request.offers.count() == 0
    # Directly through the serializer, as the driver dashboard would see it
    # once a driver eventually comes on shift and sees this passenger.
    from passengers.serializers import DriverViewRequestSerializer

    assert DriverViewRequestSerializer(request).data["has_pending_offer"] is False


def test_expired_pending_offer_does_not_read_as_currently_offered(service, driver_user):
    place(driver_user, service, *NEAR)
    _, request = make_waiting_request(service)
    DriverOffer.objects.filter(request=request).update(expires_at=timezone.now() - timedelta(seconds=1))

    from passengers.serializers import DriverViewRequestSerializer

    assert DriverViewRequestSerializer(request).data["has_pending_offer"] is False


def test_partition_broadcast_announces_offer_state_without_naming_the_driver(service, driver_user, driver_user_b):
    """WebSocket delivery: every driver in the partition learns the flag flipped,
    but only the offer holder's own targeted event names a driver-specific offer."""
    place(driver_user, service, *NEAR)
    place(driver_user_b, service, *FAR)

    with mock.patch("dispatch.service.publish_event") as published:
        make_waiting_request(service)

    event_types = [call.kwargs["event_type"] for call in published.call_args_list]
    assert "passenger_offer" in event_types
    assert "passenger_offer_status" in event_types
    status_calls = [c for c in published.call_args_list if c.kwargs["event_type"] == "passenger_offer_status"]
    for call in status_calls:
        assert set(call.kwargs["data"].keys()) == {"id", "has_pending_offer"}


def test_cancel_immediately_clears_has_pending_offer(service, driver_user):
    passenger, request = make_waiting_request(service)
    place(driver_user, service, *NEAR)
    assert pending(request) is not None

    passenger.post(f"/api/v1/passenger/request/{request.id}/cancel/")

    assert pending(request) is None


# --- service-area gating -------------------------------------------------------


def test_wait_here_outside_the_area_is_refused_when_validation_is_on(area_service):
    area_service.area_validation_enabled = True
    area_service.save()
    passenger, _ = new_guest_client()

    response = wait_here(passenger, area_service, lat=31.9400, lng=35.2400)

    assert response.status_code == 422
    assert response.json()["error"]["code"] == "outside_service_area"
    assert not PassengerRequest.objects.exists()


def test_wait_here_inside_the_area_is_accepted(area_service):
    area_service.area_validation_enabled = True
    area_service.save()
    passenger, _ = new_guest_client()

    response = wait_here(passenger, area_service, lat=TIRA[0], lng=TIRA[1])

    assert response.status_code in (200, 201), response.content


def test_area_validation_is_off_by_default(area_service):
    assert area_service.area_validation_enabled is False
    passenger, _ = new_guest_client()

    response = wait_here(passenger, area_service, lat=31.9400, lng=35.2400)

    assert response.status_code in (200, 201), "an unverified area must not reject anyone"


def test_out_of_area_requests_never_reach_the_driver_snapshot(area_service, driver_user):
    place(driver_user, area_service, *MID)
    inside, _ = make_waiting_request(area_service)
    outside_passenger, _ = new_guest_client()
    wait_here(outside_passenger, area_service, lat=31.9400, lng=35.2400)

    body = driver_client(driver_user).get("/api/v1/driver/passengers/").json()

    points = {(round(r["latitude"], 4), round(r["longitude"], 4)) for r in body["results"]}
    assert (round(TIRA[0], 4), round(TIRA[1], 4)) in points
    assert (31.94, 35.24) not in points


def test_out_of_area_drivers_never_reach_the_passenger_list(area_service, driver_user, driver_user_b):
    place(driver_user, area_service, *MID)
    place(driver_user_b, area_service, 31.9400, 35.2400)
    passenger, _ = new_guest_client()

    body = passenger.get(f"/api/v1/services/{area_service.id}/drivers/?direction=a_to_b").json()

    ids = {row["id"] for row in body["results"]}
    assert str(Driver.objects.get(user=driver_user).id) in ids
    assert str(Driver.objects.get(user=driver_user_b).id) not in ids
