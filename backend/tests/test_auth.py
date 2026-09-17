import pytest
from django.test import override_settings
from rest_framework.test import APIClient

from accounts.models import User

from .conftest import jwt_client, make_driver

pytestmark = pytest.mark.django_db


def login(email, password):
    return APIClient().post("/api/auth/driver/login/", {"email": email, "password": password}, format="json")


def test_driver_login_returns_jwt_pair_and_profile():
    make_driver(email="Driver@Example.com")
    response = login("driver@example.com", "s3cure-pass!")
    assert response.status_code == 200, response.content
    body = response.json()
    assert body["access"] and body["refresh"]
    assert body["user"]["role"] == "driver"
    assert body["driver"]["vehicle_number"] == "12-345"
    assert body["driver"]["status"] == "offline"


def test_wrong_password_uses_error_envelope():
    make_driver()
    response = login("driver@example.com", "nope")
    assert response.status_code == 401
    assert response.json()["error"]["code"] == "invalid_credentials"
    assert response.json()["error"]["message"]


def test_non_driver_account_cannot_log_in_as_driver():
    User.objects.create_user("staff@example.com", "s3cure-pass!")
    response = login("staff@example.com", "s3cure-pass!")
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "not_a_driver"


def test_refresh_rotates_and_blacklists_old_refresh_token():
    make_driver()
    tokens = login("driver@example.com", "s3cure-pass!").json()
    client = APIClient()
    first = client.post("/api/auth/token/refresh/", {"refresh": tokens["refresh"]}, format="json")
    assert first.status_code == 200
    assert first.json()["refresh"] != tokens["refresh"]
    reuse = client.post("/api/auth/token/refresh/", {"refresh": tokens["refresh"]}, format="json")
    assert reuse.status_code == 401
    assert reuse.json()["error"]["code"] == "token_not_valid"


def test_logout_blacklists_refresh_token():
    make_driver()
    tokens = login("driver@example.com", "s3cure-pass!").json()
    client = APIClient()
    client.credentials(HTTP_AUTHORIZATION=f"Bearer {tokens['access']}")
    assert client.post("/api/auth/logout/", {"refresh": tokens["refresh"]}, format="json").status_code == 204
    again = APIClient().post("/api/auth/token/refresh/", {"refresh": tokens["refresh"]}, format="json")
    assert again.status_code == 401


def test_invalid_access_token_is_rejected_with_stable_code():
    client = APIClient()
    client.credentials(HTTP_AUTHORIZATION="Bearer not-a-jwt")
    response = client.get("/api/v1/driver/me/")
    assert response.status_code == 401
    assert response.json()["error"]["code"] == "token_not_valid"


def test_driver_me_with_real_jwt():
    user = make_driver()
    response = jwt_client(user).get("/api/v1/driver/me/")
    assert response.status_code == 200
    assert response.json()["user_id"] == str(user.id)


def test_self_registration_disabled_by_default():
    response = APIClient().post(
        "/api/auth/driver/register/",
        {"email": "new@example.com", "password": "long-enough-pass", "full_name": "x"},
        format="json",
    )
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "registration_disabled"


def test_login_is_rate_limited():
    make_driver()
    with override_settings():
        codes = [login("driver@example.com", "wrong").status_code for _ in range(12)]
    assert 429 in codes
    throttled = login("driver@example.com", "wrong").json()
    assert throttled["error"]["code"] == "rate_limited"
