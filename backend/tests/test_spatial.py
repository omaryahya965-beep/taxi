import pytest
from django.contrib.gis.geos import LineString, Point
from django.db import IntegrityError, transaction
from rest_framework.test import APIClient

from passengers.lifecycle import corridor_distance_m

from .conftest import driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

# 0.001 degrees of latitude ≈ 111 m.
ON_ROUTE = (31.9050, 35.1970)
NEAR_ROUTE = (31.9059, 35.1970)  # ~100 m north
FAR_FROM_ROUTE = (31.9100, 35.1970)  # ~555 m north


def test_corridor_distance_is_geodesic_metres(routed_service):
    assert corridor_distance_m(routed_service.pk, Point(ON_ROUTE[1], ON_ROUTE[0], srid=4326)) == pytest.approx(0, abs=1)
    near = corridor_distance_m(routed_service.pk, Point(NEAR_ROUTE[1], NEAR_ROUTE[0], srid=4326))
    assert near == pytest.approx(100, rel=0.02)


def test_corridor_validation_accepts_inside_rejects_outside(routed_service, guest):
    client, _ = guest
    assert wait_here(client, routed_service, lat=NEAR_ROUTE[0], lng=NEAR_ROUTE[1]).status_code == 201

    other, _ = new_guest_client()
    response = wait_here(other, routed_service, lat=FAR_FROM_ROUTE[0], lng=FAR_FROM_ROUTE[1])
    assert response.status_code == 422
    error = response.json()["error"]
    assert error["code"] == "outside_corridor"
    assert error["details"]["corridor_width_m"] == 200
    assert 500 < error["details"]["distance_m"] < 620


def test_corridor_ignored_while_disabled(routed_service, guest):
    routed_service.corridor_validation_enabled = False
    routed_service.save()
    client, _ = guest
    assert wait_here(client, routed_service, lat=FAR_FROM_ROUTE[0], lng=FAR_FROM_ROUTE[1]).status_code == 201


def test_corridor_cannot_be_enabled_for_unverified_route(service):
    service.route_geom = LineString((35.19, 31.905), (35.20, 31.905), srid=4326)
    service.route_verified = False
    service.corridor_validation_enabled = True
    with pytest.raises(IntegrityError), transaction.atomic():
        service.save()


def test_new_geometry_resets_verification_and_bumps_version(routed_service):
    version = routed_service.version
    routed_service.set_route(LineString((35.19, 31.90), (35.195, 31.902), (35.20, 31.905), srid=4326), "geojson")
    routed_service.save()
    routed_service.refresh_from_db()
    assert routed_service.version == version + 1
    assert routed_service.route_verified is False
    assert routed_service.corridor_validation_enabled is False


def test_viewport_bbox_query_uses_postgis(service, driver_user):
    inside, _ = new_guest_client()
    outside, _ = new_guest_client()
    inside_id = wait_here(inside, service, lat=31.9050, lng=35.1970).json()["id"]
    outside_id = wait_here(outside, service, lat=31.9500, lng=35.2500).json()["id"]
    client = driver_client(driver_user)
    start_shift(client, service)

    bbox = "35.1900,31.9000,35.2050,31.9100"
    rows = client.get("/api/v1/driver/passengers/", {"bbox": bbox}).json()["results"]
    ids = {r["id"] for r in rows}
    assert inside_id in ids and outside_id not in ids

    bad = client.get("/api/v1/driver/passengers/", {"bbox": "35.3,31.9,35.2,31.8"})
    assert bad.status_code == 400
    assert bad.json()["error"]["code"] == "invalid_coordinates"


def test_service_detail_exposes_route_geometry_and_bounds(routed_service):
    body = APIClient().get(f"/api/v1/services/{routed_service.id}/").json()
    assert body["route_geojson"]["type"] == "LineString"
    assert body["route_geojson"]["coordinates"][0] == [35.19, 31.905]
    # Camera bounds = route extent grown by service_area_width_m + map_padding_m (never the bare line).
    bounds = body["bounds"]
    assert bounds["sw_lat"] < 31.905 < bounds["ne_lat"]
    assert bounds["sw_lng"] < 35.19 and bounds["ne_lng"] > 35.204
    assert body["route_verified"] is True


def test_route_replacement_api_is_staff_only(service, guest):
    client, _ = guest
    geojson = {"type": "LineString", "coordinates": [[35.19, 31.905], [35.2, 31.906], [35.204, 31.907]]}
    assert client.put(f"/api/v1/services/{service.id}/route/", {"geojson": geojson}, format="json").status_code == 403

    from accounts.models import User

    staff = User.objects.create_user("ops@example.com", "s3cure-pass!", is_staff=True)
    admin_client = APIClient()
    admin_client.force_authenticate(staff)
    response = admin_client.put(f"/api/v1/services/{service.id}/route/", {"geojson": geojson}, format="json")
    assert response.status_code == 200, response.content
    assert len(response.json()["route_geojson"]["coordinates"]) == 3
    assert response.json()["route_verified"] is False
