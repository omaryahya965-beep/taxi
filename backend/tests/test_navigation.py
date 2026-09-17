from datetime import timedelta
from unittest import mock

import pytest
import requests
from django.contrib.gis.geos import LineString
from django.core.cache import cache
from django.utils import timezone

from common import osrm
from drivers.models import Driver
from passengers.models import PassengerRequest

from .conftest import RAMALLAH, TIRA, driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

OSRM_OK = {
    "code": "Ok",
    "routes": [
        {
            "distance": 1234.5,
            "duration": 245.2,
            "geometry": {
                "type": "LineString",
                "coordinates": [[35.2034, 31.9038], [35.1990, 31.9050], [35.19048, 31.90675]],
            },
        }
    ],
}


def fake_osrm(payload=OSRM_OK, status_code=200, exc=None):
    def _get(url, params=None, timeout=None, headers=None):
        if exc:
            raise exc
        response = mock.Mock(status_code=status_code)
        response.json.return_value = payload
        return response

    return mock.patch("common.osrm.requests.get", side_effect=_get)


def route_url(request_id):
    return f"/api/v1/navigation/pickup-route/?request_id={request_id}"


@pytest.fixture
def acknowledged(service, driver_user):
    """(passenger client, driver client, request id) with the request acknowledged by driver_user."""
    passenger, _ = new_guest_client()
    request_id = wait_here(passenger, service).json()["id"]
    driver = driver_client(driver_user)
    start_shift(driver, service)
    assert driver.post(f"/api/v1/driver/passengers/{request_id}/acknowledge/").status_code == 200
    return passenger, driver, request_id


# --- OSRM parsing --------------------------------------------------------------


def test_osrm_response_parsing_maps_distance_duration_and_geometry():
    result = osrm.parse_route_response(OSRM_OK)
    assert result.distance_m == pytest.approx(1234.5)
    assert result.duration_s == pytest.approx(245.2)
    assert len(result.line.coords) == 3
    assert result.line.coords[0] == (35.2034, 31.9038)


@pytest.mark.parametrize(
    "payload",
    [
        {"code": "NoRoute", "routes": []},
        {"code": "Ok", "routes": [{"distance": 1, "duration": 1, "geometry": {"type": "LineString", "coordinates": [[35, 31]]}}]},
        {"code": "Ok", "routes": [{"geometry": {"type": "LineString", "coordinates": [[35, 31], [35.1, 31.1]]}}]},
        "not json object",
    ],
)
def test_osrm_bad_responses_raise(payload):
    with pytest.raises(osrm.OsrmError):
        osrm.parse_route_response(payload)


# --- authorized requests ---------------------------------------------------------


def test_acknowledging_driver_gets_pickup_route(acknowledged):
    _, driver, request_id = acknowledged
    with fake_osrm() as get:
        response = driver.get(route_url(request_id))
    assert response.status_code == 200, response.content
    body = response.json()
    assert body["request_id"] == request_id
    assert body["distance_m"] == 1234.5
    assert body["duration_s"] == 245.2
    assert body["geometry"]["type"] == "LineString"
    assert len(body["geometry"]["coordinates"]) == 3
    assert body["origin"] == {"lat": pytest.approx(RAMALLAH[0]), "lng": pytest.approx(RAMALLAH[1])}
    assert body["destination"] == {"lat": pytest.approx(TIRA[0]), "lng": pytest.approx(TIRA[1])}
    assert body["generated_at"]
    # Origin and destination are server positions, in lng,lat order for OSRM.
    called_url = get.call_args.args[0]
    assert f"{RAMALLAH[1]:.7f},{RAMALLAH[0]:.7f};{TIRA[1]:.7f},{TIRA[0]:.7f}" in called_url


def test_owning_passenger_gets_eta_route(acknowledged):
    passenger, _, request_id = acknowledged
    with fake_osrm():
        response = passenger.get(route_url(request_id))
    assert response.status_code == 200
    assert response.json()["duration_s"] == 245.2


def test_client_supplied_coordinates_are_ignored(acknowledged):
    _, driver, request_id = acknowledged
    with fake_osrm() as get:
        driver.get(route_url(request_id) + "&from_lat=1&from_lng=1&to_lat=2&to_lng=2")
    assert "1.0000000,1.0000000" not in get.call_args.args[0]


def test_identical_origin_is_served_from_cache(acknowledged):
    _, driver, request_id = acknowledged
    with fake_osrm() as get:
        driver.get(route_url(request_id))
        driver.get(route_url(request_id))
    assert get.call_count == 1


# --- rejections --------------------------------------------------------------------


def test_other_passenger_cannot_read_route(acknowledged):
    _, _, request_id = acknowledged
    stranger, _ = new_guest_client()
    with fake_osrm() as get:
        response = stranger.get(route_url(request_id))
    assert response.status_code == 404
    assert response.json()["error"]["code"] == "request_not_found"
    get.assert_not_called()


def test_wrong_driver_in_same_partition_is_rejected(acknowledged, service, driver_user_b):
    _, _, request_id = acknowledged
    other = driver_client(driver_user_b)
    start_shift(other, service)
    with fake_osrm() as get:
        response = other.get(route_url(request_id))
    assert response.status_code == 403
    assert response.json()["error"]["code"] == "not_request_driver"
    get.assert_not_called()


def test_driver_in_other_direction_or_service_gets_not_found(acknowledged, service, other_service, driver_user_b):
    _, _, request_id = acknowledged
    other = driver_client(driver_user_b)
    start_shift(other, service, direction="b_to_a")
    assert other.get(route_url(request_id)).status_code == 404
    start_shift(other, other_service, direction="a_to_b")
    assert other.get(route_url(request_id)).status_code == 404


def test_off_shift_driver_is_rejected(acknowledged, driver_user):
    _, driver, request_id = acknowledged
    driver.post("/api/v1/driver/end-service/")
    assert driver.get(route_url(request_id)).status_code == 404


def test_unauthenticated_is_rejected(acknowledged):
    from rest_framework.test import APIClient

    _, _, request_id = acknowledged
    assert APIClient().get(route_url(request_id)).status_code in (401, 403)


def test_waiting_request_has_no_pickup_route(service, driver_user):
    passenger, _ = new_guest_client()
    request_id = wait_here(passenger, service).json()["id"]
    driver = driver_client(driver_user)
    start_shift(driver, service)
    response = driver.get(route_url(request_id))
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "request_not_acknowledged"
    assert passenger.get(route_url(request_id)).json()["error"]["code"] == "request_not_acknowledged"


@pytest.mark.parametrize("terminal", ["pickup", "cancel"])
def test_terminal_request_has_no_pickup_route(acknowledged, terminal):
    passenger, driver, request_id = acknowledged
    if terminal == "pickup":
        driver.post(f"/api/v1/driver/passengers/{request_id}/pickup/")
    else:
        passenger.post(f"/api/v1/passenger/request/{request_id}/cancel/")
    response = driver.get(route_url(request_id))
    assert response.status_code in (404, 409)
    assert passenger.get(route_url(request_id)).status_code == 409


def test_expired_request_has_no_pickup_route(acknowledged):
    _, driver, request_id = acknowledged
    PassengerRequest.objects.filter(pk=request_id).update(expires_at=timezone.now() - timedelta(seconds=1))
    assert driver.get(route_url(request_id)).json()["error"]["code"] == "request_expired"


def test_stale_driver_location_is_not_used(acknowledged, driver_user):
    _, driver, request_id = acknowledged
    Driver.objects.filter(user=driver_user).update(last_seen=timezone.now() - timedelta(minutes=5))
    response = driver.get(route_url(request_id))
    assert response.status_code == 409
    assert response.json()["error"]["code"] == "driver_location_unavailable"


# --- routing failure ------------------------------------------------------------------


@pytest.mark.parametrize(
    "failure",
    [
        {"exc": requests.ConnectTimeout("timeout")},
        {"status_code": 502, "payload": {}},
        {"payload": {"code": "NoRoute", "routes": []}},
    ],
)
def test_routing_failure_returns_503_and_never_changes_request(acknowledged, failure):
    _, driver, request_id = acknowledged
    cache.clear()
    with fake_osrm(**failure):
        response = driver.get(route_url(request_id))
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "routing_unavailable"
    assert response.json()["error"]["message"] == "تعذر تحديث مسار الوصول"
    assert PassengerRequest.objects.get(pk=request_id).status == "acknowledged"


# --- service area / map focus ------------------------------------------------------------


def test_service_detail_exposes_service_area_and_padded_bounds(routed_service):
    from rest_framework.test import APIClient

    routed_service.service_area_width_m = 300
    routed_service.map_padding_m = 200
    routed_service.save()
    body = APIClient().get(f"/api/v1/services/{routed_service.id}/").json()

    assert body["route_geojson"]["type"] == "LineString"
    assert body["service_area_geojson"]["type"] == "Polygon"
    assert body["service_area_width_m"] == 300 and body["map_padding_m"] == 200
    # Route runs east-west along 31.905; bounds extend ~500 m (width + padding) around it.
    bounds = body["bounds"]
    assert bounds["sw_lat"] == pytest.approx(31.905 - 500 / 111_000, abs=0.0006)
    assert bounds["ne_lat"] == pytest.approx(31.905 + 500 / 111_000, abs=0.0006)
    assert bounds["sw_lng"] < 35.190 < 35.204 < bounds["ne_lng"]


def test_changing_service_area_width_bumps_version_and_bounds(routed_service):
    from rest_framework.test import APIClient

    client = APIClient()
    before = client.get(f"/api/v1/services/{routed_service.id}/").json()
    routed_service.service_area_width_m = 800
    routed_service.save()
    after = client.get(f"/api/v1/services/{routed_service.id}/").json()
    assert after["version"] == before["version"] + 1
    assert after["bounds"]["ne_lat"] > before["bounds"]["ne_lat"]


def test_service_without_route_has_center_bounds_and_no_area(service):
    from rest_framework.test import APIClient

    body = APIClient().get(f"/api/v1/services/{service.id}/").json()
    assert body["route_geojson"] is None
    assert body["service_area_geojson"] is None
    assert body["bounds"]["sw_lat"] < 31.905 < body["bounds"]["ne_lat"]


def test_driver_heading_is_stored_and_published(service, driver_user):
    client = driver_client(driver_user)
    start_shift(client, service)
    body = client.post(
        "/api/v1/driver/location/", {"latitude": 31.9041, "longitude": 35.2031, "heading": 275.5}, format="json"
    ).json()
    assert body["heading"] == 275.5
    bad = client.post("/api/v1/driver/location/", {"latitude": 31.9, "longitude": 35.2, "heading": 400}, format="json")
    assert bad.status_code == 400


def test_new_route_geometry_is_used_for_map_bounds(routed_service):
    from rest_framework.test import APIClient

    routed_service.set_route(LineString((35.10, 31.80), (35.11, 31.81), srid=4326), "geojson")
    routed_service.save()
    bounds = APIClient().get(f"/api/v1/services/{routed_service.id}/").json()["bounds"]
    assert bounds["sw_lat"] < 31.80 and bounds["ne_lat"] > 31.81
