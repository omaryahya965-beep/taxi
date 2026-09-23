"""Passenger presence is heartbeat-driven, not a flat TTL from creation.

expire_due_requests (the existing scheduler job, unchanged) reclaims a
WAITING row once its ``expires_at`` has passed. What changed is what feeds
``expires_at``: wait_here and every heartbeat push it forward by
``PASSENGER_STALE_TIMEOUT_MINUTES`` (5, by default) from *now*, not from when
"أنا هون" was first pressed -- so a passenger waited on indefinitely, as long
as heartbeats keep arriving, and expires only after a full grace period with
no heartbeat at all, however long they had already waited.
"""

from datetime import timedelta

import pytest
from django.conf import settings
from django.utils import timezone

from passengers.lifecycle import expire_due_requests
from passengers.models import PassengerRequest, RequestStatus

from .conftest import driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

GRACE = settings.TRANSPORT["PASSENGER_STALE_TIMEOUT_MINUTES"]


def heartbeat(client, request_id):
    return client.post(f"/api/v1/passenger/request/{request_id}/heartbeat/")


def set_remaining(request_id, *, minutes):
    """Simulate time passing without a heartbeat, short of expiry: move
    expires_at to [minutes] from now (still in the future), the same
    direct-update technique the existing expiry tests already use."""
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() + timedelta(minutes=minutes))


def test_wait_here_grants_the_heartbeat_grace_period_not_a_flat_ttl(service, guest):
    """service.request_ttl_min (20 by default) must NOT be what determines
    expiry any more -- only the fixed, heartbeat-renewed grace period does."""
    client, _ = guest
    assert service.request_ttl_min != GRACE  # fixture value differs from the grace period on purpose
    before = timezone.now()
    body = wait_here(client, service).json()
    expires_at = timezone.datetime.fromisoformat(body["expires_at"])
    assert before + timedelta(minutes=GRACE) - timedelta(seconds=5) <= expires_at
    assert expires_at <= before + timedelta(minutes=GRACE) + timedelta(seconds=5)


def test_heartbeat_extends_expiry_without_creating_a_duplicate(service, guest):
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    first_expiry = PassengerRequest.objects.get(pk=request_id).expires_at

    response = heartbeat(client, request_id)

    assert response.status_code == 200
    assert response.json()["id"] == request_id
    assert PassengerRequest.objects.get(pk=request_id).expires_at > first_expiry
    assert PassengerRequest.objects.count() == 1


def test_heartbeat_does_not_touch_the_confirmed_location(service, guest):
    client, _ = guest
    lat, lng = 31.90512, 35.19988
    request_id = wait_here(client, service, lat=lat, lng=lng).json()["id"]

    heartbeat(client, request_id)

    stored = PassengerRequest.objects.get(pk=request_id).location
    assert (stored.y, stored.x) == pytest.approx((lat, lng))


def test_long_wait_with_continuing_heartbeats_never_expires(service, guest):
    """The scenario the whole feature exists for: waiting far longer than the
    grace period, but a heartbeat always arrives before it elapses."""
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]

    # Simulate several heartbeat intervals, each one arriving when the
    # request is close to (but not past) its expiry -- standing in for "40
    # minutes of waiting" without a 40-minute-long test.
    for _ in range(6):
        set_remaining(request_id, minutes=1)  # ~1 minute left before expiry
        assert heartbeat(client, request_id).status_code == 200
        expire_due_requests()

    req = PassengerRequest.objects.get(pk=request_id)
    assert req.status == RequestStatus.WAITING
    assert req.expires_at > timezone.now()


def test_no_heartbeat_for_the_full_grace_period_expires_the_request(service, guest):
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]

    # No heartbeat arrives; expires_at eventually passes on its own.
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    expired_count = expire_due_requests()

    assert expired_count == 1
    req = PassengerRequest.objects.get(pk=request_id)
    assert req.status == RequestStatus.EXPIRED
    assert req.expired_at is not None


def test_expired_request_disappears_from_the_driver_snapshot(service, driver_user, guest):
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    assert request_id in {r["id"] for r in dclient.get("/api/v1/driver/passengers/").json()["results"]}

    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    expire_due_requests()

    assert request_id not in {r["id"] for r in dclient.get("/api/v1/driver/passengers/").json()["results"]}


def test_heartbeat_after_expiry_is_rejected_not_resurrected(service, guest):
    """The passenger's tab was backgrounded past the grace period; when it
    resumes and its heartbeat finally lands, the (already-gone) request must
    not be revived -- the client is expected to reconcile via
    /request/current/ instead of retrying the heartbeat."""
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))

    response = heartbeat(client, request_id)

    assert response.status_code == 409
    assert response.json()["error"]["code"] == "request_expired"
    assert PassengerRequest.objects.get(pk=request_id).status == RequestStatus.EXPIRED
    assert PassengerRequest.objects.count() == 1


def test_returning_within_grace_reconciles_to_the_same_request(service, guest):
    """current_request (what the app calls on refresh/reopen) still reports
    the SAME still-active request while inside the grace period."""
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    set_remaining(request_id, minutes=1)  # close to, but not past, expiry
    expire_due_requests()  # scheduler tick in between; must not touch it yet

    current = client.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()
    assert current["request"]["id"] == request_id
    assert current["request"]["status"] == "waiting"


def test_returning_after_expiry_does_not_restore_a_stale_request(service, guest):
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    expire_due_requests()

    current = client.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()
    assert current["request"] is None


def test_heartbeat_on_a_cancelled_request_is_rejected(service, guest):
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    client.post(f"/api/v1/passenger/request/{request_id}/cancel/")

    response = heartbeat(client, request_id)

    assert response.status_code == 409
    assert response.json()["error"]["code"] == "invalid_transition"


def test_heartbeat_requires_ownership(service, guest):
    stranger_client, _ = guest
    owner_client, _ = new_guest_client()
    request_id = wait_here(owner_client, service).json()["id"]

    response = heartbeat(stranger_client, request_id)

    assert response.status_code == 404
    assert response.json()["error"]["code"] == "request_not_found"
