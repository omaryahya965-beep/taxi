import uuid
from datetime import timedelta
from unittest import mock

import pytest
from django.utils import timezone

from drivers.models import Driver, DriverLocationEvent
from drivers.shift import mark_stale_drivers_offline
from passengers.lifecycle import expire_due_requests
from passengers.models import GuestPassenger, PassengerRequest
from passengers.retention import run_retention_cleanup

from .conftest import driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db


def cancel(client, request_id):
    return client.post(f"/api/v1/passenger/request/{request_id}/cancel/")


def test_owner_can_cancel_and_retry_is_idempotent(service, guest):
    client, _ = guest
    request_id = wait_here(client, service).json()["id"]
    first = cancel(client, request_id)
    assert first.status_code == 200
    assert first.json()["status"] == "cancelled"
    assert cancel(client, request_id).status_code == 200
    assert client.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()["request"] is None


def test_other_passenger_cannot_cancel(service, guest):
    owner, _ = guest
    request_id = wait_here(owner, service).json()["id"]
    intruder, _ = new_guest_client()
    response = cancel(intruder, request_id)
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "request_not_found"
    assert PassengerRequest.objects.get(pk=request_id).status == "waiting"


def test_driver_cannot_cancel_passenger_request(service, guest, driver_user):
    owner, _ = guest
    request_id = wait_here(owner, service).json()["id"]
    assert cancel(driver_client(driver_user), request_id).status_code == 403


def test_acknowledged_request_can_be_cancelled_by_passenger(service, guest, driver_user):
    owner, _ = guest
    request_id = wait_here(owner, service).json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    assert cancel(owner, request_id).json()["status"] == "cancelled"
    assert dclient.get("/api/v1/driver/passengers/").json()["results"] == []


def test_picked_up_request_cannot_be_cancelled(service, guest, driver_user):
    owner, _ = guest
    request_id = wait_here(owner, service).json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    dclient.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/")
    dclient.post(f"/api/v1/driver/passengers/{request_id}/pickup/")
    response = cancel(owner, request_id)
    assert response.status_code == 409
    assert response.json()["error"]["details"]["status"] == "picked_up"


def test_cancelling_an_expired_request_reports_expiry(service, guest):
    owner, _ = guest
    request_id = wait_here(owner, service).json()["id"]
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    response = cancel(owner, request_id)
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "request_expired"
    assert PassengerRequest.objects.get(pk=request_id).status == "expired"


def test_expired_requests_are_hidden_before_the_job_runs(service, guest, driver_user):
    owner, _ = guest
    request_id = wait_here(owner, service).json()["id"]
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    dclient = driver_client(driver_user)
    start_shift(dclient, service)
    assert dclient.get("/api/v1/driver/passengers/").json()["results"] == []
    assert owner.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()["request"] is None


def test_expiry_job_transitions_and_broadcasts(service, guest, driver_user):
    owner, _ = guest
    waiting_id = wait_here(owner, service, "a_to_b").json()["id"]
    acked_id = wait_here(owner, service, "b_to_a").json()["id"]
    dclient = driver_client(driver_user)
    start_shift(dclient, service, "b_to_a")
    dclient.post(f"/api/v1/driver/passengers/{acked_id}/acknowledge/")
    fresh_owner, _ = new_guest_client()
    fresh_id = wait_here(fresh_owner, service).json()["id"]

    PassengerRequest.objects.filter(pk__in=[waiting_id, acked_id]).update(expires_at=timezone.now() - timedelta(seconds=1))

    with mock.patch("passengers.lifecycle.publish_event") as publish:
        assert expire_due_requests() == 2
    statuses = dict(PassengerRequest.objects.values_list("id", "status"))
    assert statuses[uuid.UUID(waiting_id)] == "expired"
    assert statuses[uuid.UUID(acked_id)] == "expired"
    assert statuses[uuid.UUID(fresh_id)] == "waiting"

    removed = [c.kwargs for c in publish.call_args_list if c.kwargs["event_type"] == "passenger_removed"]
    assert {e["reason"] for e in removed} == {"expired"}
    assert {e["topic"] for e in removed} == {"passengers", "my_requests"}
    assert expire_due_requests() == 0


def test_stale_drivers_switched_offline(service, driver_user):
    start_shift(driver_client(driver_user), service)
    Driver.objects.update(last_seen=timezone.now() - timedelta(minutes=30))
    assert mark_stale_drivers_offline() == 1
    assert Driver.objects.get(user=driver_user).status == "offline"


def test_retention_cleanup(service, guest, driver_user):
    owner, session = guest
    old_id = wait_here(owner, service).json()["id"]
    cancel(owner, old_id)
    active_id = wait_here(owner, service).json()["id"]
    long_ago = timezone.now() - timedelta(days=60)
    PassengerRequest.objects.filter(pk=old_id).update(updated_at=long_ago)

    start_shift(driver_client(driver_user), service)
    DriverLocationEvent.objects.update(recorded_at=long_ago)

    idle, idle_session = new_guest_client()
    GuestPassenger.objects.filter(pk__in=[idle_session["guest_id"], session["guest_id"]]).update(last_seen_at=long_ago)

    result = run_retention_cleanup()
    assert result["passenger_requests"] == 1
    assert result["driver_location_events"] == 1
    assert not PassengerRequest.objects.filter(pk=old_id).exists()
    assert PassengerRequest.objects.filter(pk=active_id).exists()
    # Guest with an active request is kept even if idle; the idle guest is removed.
    assert GuestPassenger.objects.filter(pk=session["guest_id"]).exists()
    assert not GuestPassenger.objects.filter(pk=idle_session["guest_id"]).exists()
