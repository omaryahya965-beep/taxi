import uuid
from unittest import mock

import pytest
from django.contrib.gis.geos import LineString, MultiLineString, Point
from django.core.cache import cache
from rest_framework.test import APIClient

from accounts.models import User
from common import osrm
from drivers.models import Driver
from services.models import Service

# Real-world scale fixtures around Ramallah (lat, lng).
RAMALLAH = (31.9038, 35.2034)
TIRA = (31.90675, 35.19048)


@pytest.fixture(autouse=True)
def _clear_throttle_cache():
    cache.clear()
    yield
    cache.clear()


@pytest.fixture(autouse=True)
def _osrm_offline_by_default():
    """No test may reach the public OSRM server.

    Dispatch ranking therefore falls back to straight-line distance, which is
    deterministic; tests that exercise road ETAs patch ``common.osrm.table``
    themselves and so replace this stub for their duration.
    """
    with mock.patch("common.osrm.table", side_effect=osrm.OsrmError("osrm disabled in tests")):
        yield


@pytest.fixture
def service(db):
    return Service.objects.create(
        slug="ramallah-khirbat-al-tira",
        name_ar="رام الله - خربة الطيرة",
        name_en="Ramallah - Khirbat al-Tira",
        start_name="رام الله",
        end_name="خربة الطيرة",
        center=Point(35.197, 31.905, srid=4326),
        request_ttl_min=20,
        ack_ttl_min=15,
    )


@pytest.fixture
def other_service(db):
    return Service.objects.create(slug="other-route", name_ar="مسار آخر", start_name="أ", end_name="ب")


@pytest.fixture
def routed_service(service):
    # Straight east-west segment through Ramallah, ~1.3 km long.
    service.route_geom = LineString((35.190, 31.9050), (35.204, 31.9050), srid=4326)
    service.route_verified = True
    service.corridor_validation_enabled = True
    service.corridor_width_m = 200
    service.save()
    return service


@pytest.fixture
def area_service(service):
    """A service with a real drawn service area around the Ramallah - Tira line.

    The area is the buffered union of the route and the covered side streets,
    exactly as ``services.geometry`` builds it for the apps, so tests exercise
    the same polygon users see shaded on the map.
    """
    service.route_geom = LineString((35.190, 31.9050), (35.204, 31.9050), srid=4326)
    service.service_area_geom = MultiLineString(
        LineString((35.1905, 31.9045), (35.1925, 31.9080), srid=4326),
        LineString((35.1960, 31.9040), (35.1990, 31.9075), srid=4326),
        srid=4326,
    )
    service.service_area_width_m = 400
    service.save()
    return service


def make_driver(email="driver@example.com", vehicle="12-345", seats=7, password="s3cure-pass!"):
    user = User.objects.create_user(email, password, full_name="سائق")
    Driver.objects.create(user=user, vehicle_number=vehicle, seat_capacity=seats, available_seats=seats)
    return user


@pytest.fixture
def driver_user(db):
    return make_driver()


@pytest.fixture
def driver_user_b(db):
    return make_driver(email="driver.b@example.com", vehicle="99-999")


def driver_client(user) -> APIClient:
    client = APIClient()
    client.force_authenticate(user=user)
    return client


def jwt_client(user) -> APIClient:
    from rest_framework_simplejwt.tokens import RefreshToken

    client = APIClient()
    client.credentials(HTTP_AUTHORIZATION=f"Bearer {RefreshToken.for_user(user).access_token}")
    return client


def new_guest_client() -> tuple[APIClient, dict]:
    client = APIClient()
    response = client.post("/api/v1/passenger/session/", {"installation_id": str(uuid.uuid4())}, format="json")
    assert response.status_code == 201, response.content
    session = response.json()
    client.credentials(HTTP_AUTHORIZATION=f"Guest {session['guest_token']}")
    return client, session


@pytest.fixture
def guest(db):
    return new_guest_client()


def start_shift(client, service, direction="a_to_b", lat=RAMALLAH[0], lng=RAMALLAH[1]):
    response = client.post(
        "/api/v1/driver/start-service/",
        {"service_id": str(service.id), "direction": direction, "latitude": lat, "longitude": lng},
        format="json",
    )
    assert response.status_code == 200, response.content
    return response.json()


def wait_here(client, service, direction="a_to_b", lat=TIRA[0], lng=TIRA[1]):
    return client.post(
        "/api/v1/passenger/wait-here/",
        {"service_id": str(service.id), "direction": direction, "latitude": lat, "longitude": lng},
        format="json",
    )


def offer_to(request_id, driver_user):
    """Put the pending dispatch offer for a request in one driver's hands.

    Dispatch normally does this by itself; tests that set a request up before
    the driver exists (or that need a specific driver to hold the offer) use
    this instead of reaching into the model.
    """
    from dispatch.models import DriverOffer, OfferStatus
    from dispatch.service import offer_next
    from passengers.models import PassengerRequest

    DriverOffer.objects.filter(request_id=request_id, status=OfferStatus.PENDING).update(
        status=OfferStatus.CANCELLED
    )
    request = PassengerRequest.objects.select_related("service").get(pk=request_id)
    offer = offer_next(request, retry_round=True)
    assert offer is not None, "no eligible driver to offer the request to"
    assert str(offer.driver.user_id) == str(driver_user.id), (
        f"offer went to {offer.driver.user_id}, expected {driver_user.id}"
    )
    return offer
