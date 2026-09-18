"""Manual claim: a driver who once held (and lost) an offer for a still-WAITING
request may re-claim it later via the same "أنا جاي" action, bypassing whoever
currently holds the automatic offer (see docs/DISPATCH.md "Manual claim").
"""

import threading
import uuid
from datetime import timedelta

import pytest
from django.db import connection
from django.utils import timezone

from common.exceptions import ApiError
from dispatch.models import DriverOffer, OfferStatus
from dispatch import service as dispatch
from drivers.models import Driver

from .conftest import RAMALLAH, TIRA, driver_client, make_driver, new_guest_client, offer_to, start_shift, wait_here

pytestmark = pytest.mark.django_db


def make_waiting_request(service, lat=TIRA[0], lng=TIRA[1]):
    passenger, _ = new_guest_client()
    response = wait_here(passenger, service, lat=lat, lng=lng)
    assert response.status_code in (200, 201), response.content
    return passenger, response.json()["id"]


def place(user, service, lat=RAMALLAH[0], lng=RAMALLAH[1], direction="a_to_b", seats=7):
    client = driver_client(user)
    start_shift(client, service, direction=direction, lat=lat, lng=lng)
    Driver.objects.filter(user=user).update(available_seats=seats)
    return client


def pending_offer(request_id):
    return DriverOffer.objects.filter(request_id=request_id, status=OfferStatus.PENDING).first()


def expire(offer):
    DriverOffer.objects.filter(pk=offer.pk).update(expires_at=timezone.now() - timedelta(seconds=1))
    assert dispatch.expire_due_offers() == 1


# --- timeout -> manual claim ---------------------------------------------------


def test_offer_timeout_then_original_holder_manually_claims(service, driver_user, driver_user_b):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client, other_client = (first_client, second_client) if str(first.driver.user_id) == str(driver_user.id) else (second_client, first_client)

    expire(first)
    second = pending_offer(request_id)
    assert second is not None and second.driver_id != first.driver_id

    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 200, response.content
    assert response.json()["acknowledged_by"] == str(first.driver_id)
    assert other_client.get("/api/v1/driver/offer/").json()["offer"] is None


# --- decline -> manual claim ----------------------------------------------------


def test_decline_then_original_holder_manually_claims(service, driver_user, driver_user_b):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client, other_client = (first_client, second_client) if str(first.driver.user_id) == str(driver_user.id) else (second_client, first_client)

    decline_response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/decline/")
    assert decline_response.status_code == 200, decline_response.content

    second = pending_offer(request_id)
    assert second is not None and second.driver_id != first.driver_id

    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 200, response.content
    assert response.json()["acknowledged_by"] == str(first.driver_id)


# --- current-offer revocation ---------------------------------------------------


def test_manual_claim_revokes_the_current_offer_holder(service, driver_user, driver_user_b):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client, other_client = (first_client, second_client) if str(first.driver.user_id) == str(driver_user.id) else (second_client, first_client)
    expire(first)
    second = pending_offer(request_id)

    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 200, response.content

    second.refresh_from_db()
    assert second.status == OfferStatus.CANCELLED
    assert second.resolution_reason == "manual_claim_override"
    assert other_client.get("/api/v1/driver/offer/").json()["offer"] is None


def test_manual_claim_notifies_the_current_holder_of_revocation(service, driver_user, driver_user_b):
    from unittest import mock

    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client, other_client = (first_client, second_client) if str(first.driver.user_id) == str(driver_user.id) else (second_client, first_client)
    expire(first)

    with mock.patch("dispatch.service.publish_event") as published:
        response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 200, response.content

    revoked_events = [
        c for c in published.call_args_list
        if c.kwargs.get("event_type") == "passenger_offer_revoked"
    ]
    assert len(revoked_events) == 1
    assert revoked_events[0].kwargs["reason"] == "manual_claim_override"


# --- never-offered rejection ----------------------------------------------------


def test_driver_with_no_offer_history_cannot_manually_claim(service, driver_user):
    place(driver_user, service)
    _, request_id = make_waiting_request(service)

    # driver_user holds the only offer ever created for this request; a
    # second driver who joined afterwards and was never ranked for it has
    # zero offer history.
    never_offered_user = make_driver(email="never-offered@example.com", vehicle="NO-1")
    never_offered_client = place(never_offered_user, service, lat=RAMALLAH[0] - 0.001, lng=RAMALLAH[1] - 0.001)
    assert not DriverOffer.objects.filter(request_id=request_id, driver__user=never_offered_user).exists()

    response = never_offered_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_offered"


# --- eligibility failures --------------------------------------------------------


def test_manual_claim_rejected_when_driver_went_off_shift(service, driver_user, driver_user_b):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client = first_client if str(first.driver.user_id) == str(driver_user.id) else second_client
    holder_user = driver_user if str(first.driver.user_id) == str(driver_user.id) else driver_user_b
    expire(first)

    from drivers.models import DriverStatus

    Driver.objects.filter(user=holder_user).update(status=DriverStatus.OFFLINE)
    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "driver_not_active"


def test_manual_claim_rejected_when_driver_has_no_seats(service, driver_user, driver_user_b):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client = first_client if str(first.driver.user_id) == str(driver_user.id) else second_client
    holder_user = driver_user if str(first.driver.user_id) == str(driver_user.id) else driver_user_b
    expire(first)

    Driver.objects.filter(user=holder_user).update(available_seats=0)
    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_eligible_to_claim"


def test_manual_claim_rejected_when_driver_gps_is_stale(service, driver_user, driver_user_b, settings):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client = first_client if str(first.driver.user_id) == str(driver_user.id) else second_client
    holder_user = driver_user if str(first.driver.user_id) == str(driver_user.id) else driver_user_b
    expire(first)

    cutoff = timezone.now() - timedelta(seconds=settings.TRANSPORT["DRIVER_ACTIVE_SECONDS"] + 60)
    Driver.objects.filter(user=holder_user).update(last_seen=cutoff)
    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_eligible_to_claim"


def test_manual_claim_rejected_when_driver_is_busy_with_another_acknowledged_passenger(service, driver_user, driver_user_b):
    first_client = place(driver_user, service)
    second_client = place(driver_user_b, service, lat=RAMALLAH[0] + 0.001, lng=RAMALLAH[1] + 0.001)
    _, request_id = make_waiting_request(service)

    first = pending_offer(request_id)
    holder_client = first_client if str(first.driver.user_id) == str(driver_user.id) else second_client
    holder_user = driver_user if str(first.driver.user_id) == str(driver_user.id) else driver_user_b
    expire(first)

    # The holder picks up an unrelated second passenger before trying to
    # manually claim the first one back.
    _, other_request_id = make_waiting_request(service)
    offer_to(other_request_id, holder_user)
    ack_response = holder_client.post(f"/api/v1/driver/passengers/{other_request_id}/acknowledge/")
    assert ack_response.status_code == 200, ack_response.content

    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_eligible_to_claim"


def test_manual_claim_rejected_when_driver_drifted_outside_service_area(area_service, driver_user, driver_user_b):
    inside_a = (31.90680, 35.19060)
    inside_b = (31.90680, 35.19060 + 0.0005)
    outside = (31.9400, 35.2400)

    first_client = place(driver_user, area_service, *inside_a)
    second_client = place(driver_user_b, area_service, *inside_b)
    _, request_id = make_waiting_request(area_service, lat=TIRA[0], lng=TIRA[1])

    first = pending_offer(request_id)
    holder_client = first_client if str(first.driver.user_id) == str(driver_user.id) else second_client
    holder_user = driver_user if str(first.driver.user_id) == str(driver_user.id) else driver_user_b
    expire(first)

    Driver.objects.filter(user=holder_user).update(location=f"POINT({outside[1]} {outside[0]})")
    response = holder_client.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "not_eligible_to_claim"


# --- simultaneous claim race ----------------------------------------------------


def run_concurrently(fn, args_list):
    barrier = threading.Barrier(len(args_list))
    results = [None] * len(args_list)

    def worker(index, args):
        try:
            barrier.wait()
            results[index] = ("ok", fn(*args))
        except ApiError as exc:
            results[index] = ("error", exc.error_code)
        except Exception as exc:  # pragma: no cover - surfaced by assertions
            results[index] = ("crash", repr(exc))
        finally:
            connection.close()

    threads = [threading.Thread(target=worker, args=(i, a)) for i, a in enumerate(args_list)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(timeout=30)
    return results


@pytest.mark.django_db(transaction=True)
def test_two_former_holders_racing_a_manual_claim_only_one_wins(service):
    from passengers.lifecycle import acknowledge_request
    from passengers.models import PassengerRequest

    guest, _ = new_guest_client()
    response = wait_here(guest, service)
    assert response.status_code in (200, 201), response.content
    request_id = response.json()["id"]
    req = PassengerRequest.objects.get(pk=request_id)

    racers = [make_driver(email=f"claimrace{i}@example.com", vehicle=f"CR-{i}") for i in range(3)]
    for i, user in enumerate(racers):
        place(user, service, lat=RAMALLAH[0] + i * 0.0005, lng=RAMALLAH[1] + i * 0.0005)

    # Give every racer offer history for this request (each one is offered in
    # turn and then times out), so all three are eligible to manually claim.
    for _ in racers:
        offer = pending_offer(request_id)
        assert offer is not None
        expire(offer)
    # The final round's offer went live to whichever driver was ranked last;
    # cancel it so nobody currently holds a live offer -- every racer must go
    # through the manual-claim path, not the normal accept path.
    DriverOffer.objects.filter(request=req, status=OfferStatus.PENDING).update(status=OfferStatus.CANCELLED)
    req.refresh_from_db()
    assert req.status == "waiting"

    results = run_concurrently(lambda u: acknowledge_request(u, req.pk).acknowledged_by_id, [(u,) for u in racers])
    winners = [r for r in results if r[0] == "ok"]
    losers = [r for r in results if r[0] == "error"]
    assert len(winners) == 1, results
    assert all(code == "already_acknowledged" for _, code in losers), results

    req.refresh_from_db()
    assert req.status == "acknowledged"
    assert str(req.acknowledged_by_id) == str(winners[0][1])
