"""Real concurrent transactions (separate DB connections per thread)."""

import threading
import uuid

import pytest
from django.db import connection

from common.exceptions import ApiError
from passengers.lifecycle import wait_here
from passengers.models import GuestPassenger, PassengerRequest

from .conftest import TIRA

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
