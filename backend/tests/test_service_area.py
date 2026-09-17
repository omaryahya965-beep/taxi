"""Two independent geometries: the fixed SERVICE route centerline (route_geom) and
the optional broader covered-streets network (service_area_geom), used only to
focus the map -- never to reject passengers."""

import pytest
from django.contrib.gis.geos import LineString, MultiLineString, Point
from rest_framework.test import APIClient

from accounts.models import User
from services.routing import RouteBuildError, geojson_to_multilinestring

pytestmark = pytest.mark.django_db


def area_url(service_id):
    return f"/api/v1/services/{service_id}/service-area/"


def detail(service_id):
    return APIClient().get(f"/api/v1/services/{service_id}/").json()


def staff_client():
    staff = User.objects.create_user("ops-area@example.com", "s3cure-pass!", is_staff=True)
    client = APIClient()
    client.force_authenticate(staff)
    return client


# --- geojson_to_multilinestring -------------------------------------------------------


def test_parses_feature_collection_of_separate_linestrings():
    geojson = {
        "type": "FeatureCollection",
        "features": [
            {"type": "Feature", "properties": {}, "geometry": {"type": "LineString", "coordinates": [[35.19, 31.905], [35.191, 31.906]]}},
            {"type": "Feature", "properties": {}, "geometry": {"type": "LineString", "coordinates": [[35.20, 31.907], [35.201, 31.908], [35.202, 31.909]]}},
        ],
    }
    multi = geojson_to_multilinestring(geojson)
    assert isinstance(multi, MultiLineString)
    assert multi.num_geom == 2


def test_parses_raw_multilinestring():
    geojson = {"type": "MultiLineString", "coordinates": [[[35.19, 31.905], [35.191, 31.906]]]}
    assert geojson_to_multilinestring(geojson).num_geom == 1


def test_skips_non_linestring_features_and_short_lines():
    geojson = {
        "type": "FeatureCollection",
        "features": [
            {"type": "Feature", "geometry": {"type": "Point", "coordinates": [35.19, 31.905]}},
            {"type": "Feature", "geometry": {"type": "LineString", "coordinates": [[35.19, 31.905]]}},  # 1 point: dropped
            {"type": "Feature", "geometry": {"type": "LineString", "coordinates": [[35.19, 31.905], [35.192, 31.907]]}},
        ],
    }
    assert geojson_to_multilinestring(geojson).num_geom == 1


def test_empty_collection_is_rejected():
    with pytest.raises(RouteBuildError):
        geojson_to_multilinestring({"type": "FeatureCollection", "features": []})


def test_invalid_coordinates_are_rejected():
    geojson = {"type": "LineString", "coordinates": [[999, 999], [1, 1]]}
    with pytest.raises(RouteBuildError):
        geojson_to_multilinestring(geojson)


# --- geometry computation --------------------------------------------------------------


def test_area_network_widens_bounds_beyond_the_route_alone(routed_service):
    before = detail(routed_service.id)["bounds"]
    # A street segment well north of the route (route runs along lat 31.905).
    routed_service.set_service_area(
        MultiLineString(LineString((35.195, 31.912), (35.196, 31.913), srid=4326), srid=4326)
    )
    routed_service.save()
    after = detail(routed_service.id)
    assert after["version"] > 0
    assert after["bounds"]["ne_lat"] > before["ne_lat"] + 0.001, "the traced street must be inside the new bounds"
    # Disjoint from the route (deliberately, in this test) -> a MultiPolygon is
    # the correct PostGIS result, not a bug; real traced networks overlap the
    # route and typically produce a single Polygon.
    assert after["service_area_geojson"]["type"] in ("Polygon", "MultiPolygon")


def test_area_network_change_bumps_version_but_not_route_verification(routed_service):
    version = routed_service.version
    assert routed_service.route_verified is True
    routed_service.set_service_area(MultiLineString(LineString((35.19, 31.905), (35.20, 31.906), srid=4326), srid=4326))
    routed_service.save()
    routed_service.refresh_from_db()
    assert routed_service.version == version + 1
    assert routed_service.route_verified is True, "the area network is a map-focus concern, not route verification"
    assert routed_service.corridor_validation_enabled is True


def test_without_area_network_falls_back_to_buffering_the_route_alone(routed_service):
    assert routed_service.service_area_geom is None
    body = detail(routed_service.id)
    assert body["service_area_geojson"]["type"] == "Polygon"


def test_area_network_alone_without_any_route_still_produces_a_service_area(service):
    assert service.route_geom is None
    service.set_service_area(MultiLineString(LineString((35.19, 31.905), (35.20, 31.906), srid=4326), srid=4326))
    service.save()
    body = detail(service.id)
    assert body["route_geojson"] is None, "no primary route was ever set"
    assert body["service_area_geojson"]["type"] in ("Polygon", "MultiPolygon")
    assert body["bounds"] is not None


def test_service_area_geom_requires_at_least_one_line(service):
    service.service_area_geom = MultiLineString([], srid=4326)
    with pytest.raises(Exception):
        service.full_clean()


# --- office point -----------------------------------------------------------------------


def test_office_point_exposed_as_landmark(service):
    assert detail(service.id)["office"] is None
    service.office_point = Point(35.2034, 31.9038, srid=4326)
    service.save()
    office = detail(service.id)["office"]
    assert office == {"lat": pytest.approx(31.9038), "lng": pytest.approx(35.2034)}


def test_office_point_does_not_affect_bounds_or_version(routed_service):
    before = detail(routed_service.id)
    routed_service.office_point = Point(40.0, 40.0, srid=4326)  # deliberately far away
    routed_service.save()
    after = detail(routed_service.id)
    assert after["version"] == before["version"]
    assert after["bounds"] == before["bounds"]


# --- service-area update endpoint (staff-only, mirrors the route endpoint) -------------


def test_service_area_endpoint_is_staff_only(service, guest):
    client, _ = guest
    geojson = {"type": "LineString", "coordinates": [[35.19, 31.905], [35.20, 31.906]]}
    assert client.put(area_url(service.id), {"geojson": geojson}, format="json").status_code == 403


def test_staff_can_replace_service_area_via_api(service):
    geojson = {
        "type": "FeatureCollection",
        "features": [
            {"type": "Feature", "geometry": {"type": "LineString", "coordinates": [[35.19, 31.905], [35.191, 31.906]]}},
            {"type": "Feature", "geometry": {"type": "LineString", "coordinates": [[35.20, 31.907], [35.201, 31.908]]}},
        ],
    }
    response = staff_client().put(area_url(service.id), {"geojson": geojson}, format="json")
    assert response.status_code == 200, response.content
    assert response.json()["service_area_geojson"] is not None
    service.refresh_from_db()
    assert service.service_area_geom.num_geom == 2


def test_service_area_endpoint_never_touches_route_state(routed_service):
    geojson = {"type": "LineString", "coordinates": [[35.19, 31.905], [35.20, 31.906]]}
    response = staff_client().put(area_url(routed_service.id), {"geojson": geojson}, format="json")
    assert response.status_code == 200
    routed_service.refresh_from_db()
    assert routed_service.route_verified is True
    assert routed_service.corridor_validation_enabled is True


def test_service_area_endpoint_rejects_bad_geojson(service):
    response = staff_client().put(area_url(service.id), {"geojson": {"type": "Point", "coordinates": [1, 1]}}, format="json")
    assert response.status_code == 400
