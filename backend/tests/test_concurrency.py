"""Real concurrent transactions (separate DB connections per thread)."""

import threading
import uuid

import pytest
from django.db import connection

from common.exceptions import ApiError
from drivers.shift import start_service
from passengers.lifecycle import acknowledge_request, wait_here
from passengers.models import GuestPassenger, PassengerRequest

from .conftest import RAMALLAH, TIRA, make_driver

pytestmark = pytest.mark.django_db(transaction=True)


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


def test_two_drivers_racing_for_one_passenger_exactly_one_wins(service):
    guest, _ = GuestPassenger.create_with_token(uuid.uuid4())
    req, _ = wait_here(guest, service_id=service.id, direction="a_to_b", latitude=TIRA[0], longitude=TIRA[1])

    drivers = [make_driver(email=f"racer{i}@example.com", vehicle=f"R-{i}") for i in range(4)]
    for user in drivers:
        start_service(user, service_id=service.id, direction="a_to_b", latitude=RAMALLAH[0], longitude=RAMALLAH[1])

    for _round in range(5):
        PassengerRequest.objects.filter(pk=req.pk).update(status="waiting", acknowledged_by=None, acknowledged_at=None)
        results = run_concurrently(lambda u: acknowledge_request(u, req.pk).acknowledged_by_id, [(u,) for u in drivers])
        winners = [r for r in results if r[0] == "ok"]
        losers = [r for r in results if r[0] == "error"]
        assert len(winners) == 1, results
        assert all(code == "already_acknowledged" for _, code in losers), results
        req.refresh_from_db()
        assert req.status == "acknowledged"
        assert req.acknowledged_by_id == winners[0][1]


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
