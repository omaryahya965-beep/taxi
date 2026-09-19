"""The service-area polygon is a persisted, precomputed artifact: built when its
inputs change, read (never rebuilt) at runtime. See services/geometry.py."""

from unittest import mock

import pytest
from django.contrib.gis.geos import LineString, MultiLineString, Point
from django.core.cache import cache
from django.core.management import call_command

from common.exceptions import ApiError
from services import geometry
from services.models import Service

from .conftest import driver_client, new_guest_client, start_shift, wait_here

pytestmark = pytest.mark.django_db

INSIDE = Point(35.1990, 31.9050, srid=4326)
FAR = Point(35.30, 31.98, srid=4326)


def _boom(*_a, **_k):
    raise AssertionError("the polygon was rebuilt outside an operator action")


def test_polygon_is_generated_and_persisted_on_save(area_service):
    fresh = Service.objects.get(pk=area_service.pk)
    assert fresh.area_polygon is not None and fresh.area_polygon.valid
    assert fresh.area_inputs_hash and fresh.map_derived["bounds"]
    assert geometry.covers_point(fresh, INSIDE) and not geometry.covers_point(fresh, FAR)


def test_source_network_is_never_overwritten_by_generation(area_service):
    before = (area_service.route_geom.ewkt, area_service.service_area_geom.ewkt)
    area_service.service_area_width_m = 500
    area_service.save()
    after = Service.objects.get(pk=area_service.pk)
    assert (after.route_geom.ewkt, after.service_area_geom.ewkt) == before


def test_width_or_source_change_regenerates_but_unrelated_metadata_does_not(area_service):
    original = Service.objects.get(pk=area_service.pk)
    old_hash, old_area = original.area_inputs_hash, original.area_polygon.area

    # Unrelated metadata: no regeneration at all.
    with mock.patch.object(geometry, "_compute", side_effect=_boom):
        original.name_ar = "اسم جديد"
        original.request_ttl_min = 30
        original.save()
    assert Service.objects.get(pk=area_service.pk).area_inputs_hash == old_hash

    # Width: regenerates, polygon actually changes.
    original.service_area_width_m = 800
    original.save()
    wider = Service.objects.get(pk=area_service.pk)
    assert wider.area_inputs_hash != old_hash
    assert wider.area_polygon.area > old_area

    # Source network: regenerates again.
    width_hash = wider.area_inputs_hash
    wider.service_area_geom = MultiLineString(LineString((35.19, 31.90), (35.19, 31.91), srid=4326), srid=4326)
    wider.save()
    rebuilt = Service.objects.get(pk=area_service.pk)
    assert rebuilt.area_inputs_hash != width_hash
    assert geometry.is_stale(rebuilt) is False


def test_cache_flush_never_rebuilds_the_polygon(area_service, monkeypatch):
    service = Service.objects.get(pk=area_service.pk)
    cache.clear()  # "Redis flush"
    monkeypatch.setattr(geometry, "_compute", _boom)
    assert geometry.covers_point(service, INSIDE)
    assert geometry.map_geometry(service)["service_area_geojson"]["type"] == "Polygon"


def test_live_actions_never_rebuild_the_polygon(area_service, driver_user, monkeypatch):
    area_service.area_validation_enabled = True
    area_service.save()  # operator action: may build
    monkeypatch.setattr(geometry, "_compute", _boom)
    client = driver_client(driver_user)
    start_shift(client, area_service, "a_to_b", lat=INSIDE.y, lng=INSIDE.x)
    assert client.post("/api/v1/driver/location/", {"latitude": 31.9051, "longitude": 35.1991}, format="json").status_code == 200
    guest, _ = new_guest_client()
    assert wait_here(guest, area_service, lat=INSIDE.y, lng=INSIDE.x).status_code in (200, 201)
    assert client.get(f"/api/v1/services/{area_service.id}/drivers/").status_code == 200
    assert client.get(f"/api/v1/services/{area_service.id}/").status_code == 200
    assert client.post("/api/v1/driver/end-service/").status_code == 200


def test_not_ready_service_fails_clearly_instead_of_building_in_a_request(area_service, driver_user, monkeypatch):
    Service.objects.filter(pk=area_service.pk).update(area_inputs_hash="")  # simulates a bypassed/never-generated row
    area_service.refresh_from_db()
    area_service.area_validation_enabled = True
    Service.objects.filter(pk=area_service.pk).update(area_validation_enabled=True)
    monkeypatch.setattr(geometry, "_compute", _boom)
    with pytest.raises(ApiError) as exc:
        geometry.covers_point(Service.objects.get(pk=area_service.pk), INSIDE)
    assert exc.value.error_code == "service_geometry_not_ready"
    response = driver_client(driver_user).post(
        "/api/v1/driver/start-service/",
        {"service_id": str(area_service.id), "direction": "a_to_b", "latitude": INSIDE.y, "longitude": INSIDE.x},
        format="json",
    )
    assert response.status_code == 503
    assert response.json()["error"]["code"] == "service_geometry_not_ready"


def test_regenerate_command_fixes_not_ready_and_check_reports_it(area_service):
    Service.objects.filter(pk=area_service.pk).update(area_inputs_hash="")
    with pytest.raises(Exception):
        call_command("regenerate_service_geometry", "--check")
    call_command("regenerate_service_geometry", "--service", area_service.slug)
    call_command("regenerate_service_geometry", "--check")  # ok now, no exception
    assert geometry.is_ready(Service.objects.get(pk=area_service.pk))


def test_service_area_import_leaves_geometry_immediately_ready(area_service, tmp_path):
    path = tmp_path / "net.geojson"
    path.write_text(
        '{"type":"FeatureCollection","features":[{"type":"Feature","properties":{},"geometry":'
        '{"type":"LineString","coordinates":[[35.19,31.905],[35.20,31.906],[35.21,31.905]]}}]}',
        encoding="utf-8",
    )
    old = Service.objects.get(pk=area_service.pk).area_inputs_hash
    call_command("import_service_area_geojson", "--service", area_service.slug, "--file", str(path))
    fresh = Service.objects.get(pk=area_service.pk)
    assert fresh.area_inputs_hash != old and not geometry.is_stale(fresh)
    assert geometry.covers_point(fresh, Point(35.20, 31.906, srid=4326))


def test_services_have_isolated_polygons(area_service, other_service):
    other = Service.objects.get(pk=other_service.pk)
    other.route_geom = LineString((35.30, 31.98), (35.31, 31.98), srid=4326)
    other.save()
    a, b = Service.objects.get(pk=area_service.pk), Service.objects.get(pk=other_service.pk)
    assert geometry.covers_point(a, INSIDE) and not geometry.covers_point(b, INSIDE)
    assert geometry.covers_point(b, Point(35.305, 31.98, srid=4326)) and not geometry.covers_point(a, Point(35.305, 31.98, srid=4326))
