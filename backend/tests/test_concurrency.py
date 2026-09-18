"""Real concurrent transactions (separate DB connections per thread)."""

import threading
import uuid

import pytest
from django.db import connection

from common.exceptions import ApiError
from dispatch.models import DriverOffer, OfferStatus
from dispatch.service import offer_next
from drivers.models import Driver
from drivers.shift import start_service
from passengers.lifecycle import acknowledge_request, wait_here
from passengers.models import GuestPassenger, PassengerRequest

from .conftest import RAMALLAH, TIRA, make_driver

pytestmark = pytest.mark.django_db(transaction=True)


def force_offer(request, driver_user):
    """Hand the pending offer for ``request`` to one specific driver."""
    DriverOffer.objects.filter(request=request, status=OfferStatus.PENDING).update(status=OfferStatus.CANCELLED)
    chosen = Driver.objects.get(user=driver_user)
    others = list(Driver.objects.exclude(pk=chosen.pk).values_list("id", flat=True))
    offer = offer_next(request, exclude_driver_ids=others, retry_round=True)
    assert offer is not None and offer.driver_id == chosen.id
    return offer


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


def test_drivers_racing_for_one_passenger_only_the_offered_one_wins(service):
    """Four drivers claim the same passenger at once, every round.

    The winner is always the driver holding the pending offer, and the others
    are refused by the server rather than by a hidden button. Repeating the
    round with a freshly offered driver shows the outcome follows the offer,
    not who happened to hit the endpoint first.
    """
    guest, _ = GuestPassenger.create_with_token(uuid.uuid4())
    req, _ = wait_here(guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])

    drivers = [make_driver(email=f"racer{i}@example.com", vehicle=f"R-{i}") for i in range(4)]
    for user in drivers:
        start_service(user, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])

    for offered_user in drivers:
        PassengerRequest.objects.filter(pk=req.pk).update(status="waiting", acknowledged_by=None, acknowledged_at=None)
        req.refresh_from_db()
        # Clear all offer history between rounds: a driver who held (and lost)
        # an earlier round's offer would otherwise be eligible to manually
        # claim this round too (see tests/test_manual_claim.py), which is
        # correct new behavior but would make this specific test's "only the
        # currently forced driver may legitimately win" premise ambiguous.
        DriverOffer.objects.filter(request=req).delete()
        offer = force_offer(req, offered_user)

        results = run_concurrently(lambda u: acknowledge_request(u, req.pk).acknowledged_by_id, [(u,) for u in drivers])
        winners = [r for r in results if r[0] == "ok"]
        losers = [r for r in results if r[0] == "error"]
        assert len(winners) == 1, results
        # Both refusals are correct and which one a loser gets is pure timing:
        # threads that blocked on the row lock until the winner committed see
        # the request already acknowledged, earlier ones see no offer of theirs.
        assert all(code in ("not_offered", "already_acknowledged") for _, code in losers), results

        req.refresh_from_db()
        assert req.status == "acknowledged"
        assert req.acknowledged_by_id == winners[0][1] == offer.driver_id
        offer.refresh_from_db()
        assert offer.status == "accepted"


def test_same_driver_double_tapping_accept_acknowledges_once(service, driver_user):
    """A double tap (or a retried request) must not produce two transitions."""
    guest, _ = GuestPassenger.create_with_token(uuid.uuid4())
    req, _ = wait_here(guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
    start_service(driver_user, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])
    req.refresh_from_db()
    force_offer(req, driver_user)

    results = run_concurrently(lambda: acknowledge_request(driver_user, req.pk).acknowledged_by_id, [() for _ in range(6)])
    assert all(r[0] == "ok" for r in results), results
    assert len({r[1] for r in results}) == 1
    req.refresh_from_db()
    assert req.status == "acknowledged"
    assert DriverOffer.objects.filter(request=req, status="accepted").count() == 1


def test_concurrent_wait_here_from_same_passenger_creates_one_row(service):
    guest, _ = GuestPassenger.create_with_token(uuid.uuid4())

    def press():
        req, created = wait_here(guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])
        return (str(req.pk), created)

    results = run_concurrently(press, [() for _ in range(8)])
    assert all(r[0] == "ok" for r in results), results
    ids = {r[1][0] for r in results}
    assert len(ids) == 1
    assert sum(1 for r in results if r[1][1]) == 1
    assert PassengerRequest.objects.filter(passenger=guest).count() == 1
