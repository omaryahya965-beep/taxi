import uuid

import pytest
from rest_framework.test import APIClient

from passengers.models import GuestPassenger

from .conftest import driver_client, new_guest_client, wait_here

pytestmark = pytest.mark.django_db


def test_new_session_issues_token_and_stores_only_hash():
    client, session = new_guest_client()
    assert session["created"] is True
    guest = GuestPassenger.objects.get(pk=session["guest_id"])
    secret = session["guest_token"].split(".")[2]
    assert secret not in guest.secret_hash
    assert guest.secret_hash == GuestPassenger.hash_secret(secret)


def test_restoring_with_stored_token_returns_same_identity():
    _, session = new_guest_client()
    response = APIClient().post(
        "/api/v1/passenger/session/",
        {"installation_id": str(uuid.uuid4()), "guest_token": session["guest_token"]},
        format="json",
    )
    assert response.status_code == 200
    assert response.json()["guest_id"] == session["guest_id"]
    assert response.json()["created"] is False


def test_forged_token_gets_a_fresh_identity_not_the_victims():
    _, session = new_guest_client()
    forged = f"g1.{session['guest_id']}.not-the-secret"
    response = APIClient().post(
        "/api/v1/passenger/session/", {"installation_id": str(uuid.uuid4()), "guest_token": forged}, format="json"
    )
    assert response.status_code == 201
    assert response.json()["guest_id"] != session["guest_id"]


def test_forged_token_rejected_on_protected_endpoint(service):
    _, session = new_guest_client()
    client = APIClient()
    client.credentials(HTTP_AUTHORIZATION=f"Guest g1.{session['guest_id']}.wrong")
    response = wait_here(client, service)
    assert response.status_code in (401, 403)
    assert response.json()["error"]["code"] in ("authentication_failed", "not_authenticated")


def test_blocked_guest_cannot_act(service):
    client, session = new_guest_client()
    GuestPassenger.objects.filter(pk=session["guest_id"]).update(is_blocked=True)
    assert wait_here(client, service).status_code in (401, 403)


def test_active_request_restores_after_restart(service):
    client, session = new_guest_client()
    created = wait_here(client, service, direction="b_to_a").json()

    # "Restart": new client object, same persisted token.
    restarted = APIClient()
    restored = restarted.post(
        "/api/v1/passenger/session/",
        {"installation_id": str(uuid.uuid4()), "guest_token": session["guest_token"]},
        format="json",
    ).json()
    restarted.credentials(HTTP_AUTHORIZATION=f"Guest {restored['guest_token']}")
    # Direction omitted: the app does not know which direction it was waiting in.
    current = restarted.get(f"/api/v1/passenger/request/current/?service_id={service.id}").json()
    assert current["request"]["id"] == created["id"]
    assert current["request"]["direction"] == "b_to_a"
    assert current["request"]["status"] == "waiting"


def test_guest_cannot_use_driver_endpoints(guest):
    client, _ = guest
    assert client.get("/api/v1/driver/passengers/").status_code == 403
    assert client.get("/api/v1/driver/me/").status_code == 403


def test_driver_cannot_use_passenger_endpoints(driver_user, service):
    client = driver_client(driver_user)
    response = wait_here(client, service)
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "permission_denied"
