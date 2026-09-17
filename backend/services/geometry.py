"""Map geometry derived from a service, computed in PostGIS (metres on the geography type).

Two independent input geometries, never confused with each other:

* Service.route_geom         PRIMARY route centerline (single driving line)
* Service.service_area_geom  optional network of covered streets (traced separately;
                              may be a much wider network than the single centerline)

From these:

* service area   polygon: buffer(union(route_geom, service_area_geom), service_area_width_m)
                  -- falls back to buffering route_geom alone when no network was traced,
                  and to a circle around Service.center when there is no route at all.
* map focus       service area buffered again by map_padding_m, as a bounding box

Passenger and driver apps both consume these values; nothing is hardcoded client-side.
"""

import json

from django.contrib.gis.geos import GEOSGeometry
from django.core.cache import cache
from django.db import connection

from common.geo import SRID_WGS84

# Used for the camera when a service has a center point but no route yet.
CENTER_ONLY_RADIUS_M = 1000
CACHE_SECONDS = 3600


def map_geometry(service) -> dict:
    """``{"service_area_geojson": Polygon|None, "bounds": {...}|None, "center": {...}|None}``.

    Cached per service version: any change to route/area network/width/padding
    bumps the version (see Service.VERSIONED_FIELDS), which invalidates this.
    """
    key = f"service-map-geometry:{service.pk}:{service.version}"
    cached = cache.get(key)
    if cached is not None:
        return cached
    result = _compute(service)
    cache.set(key, result, CACHE_SECONDS)
    return result


def service_area_polygon(service):
    """The service area as a queryable geometry, or ``None`` when undefined.

    Deliberately the *same* polygon ``map_geometry`` hands to the apps: what a
    user sees shaded on the map is exactly what the server tests points
    against, so coverage can never disagree between display and enforcement.
    """
    key = f"service-area-polygon:{service.pk}:{service.version}"
    cached = cache.get(key)
    if cached is not None:
        return GEOSGeometry(cached, srid=SRID_WGS84) if cached else None
    geojson = map_geometry(service).get("service_area_geojson")
    if not geojson:
        cache.set(key, "", CACHE_SECONDS)
        return None
    polygon = GEOSGeometry(json.dumps(geojson), srid=SRID_WGS84)
    cache.set(key, polygon.hexewkb.decode("ascii"), CACHE_SECONDS)
    return polygon


def covers_point(service, point) -> bool:
    """True when the service area covers ``point``; True when no area is defined."""
    polygon = service_area_polygon(service)
    return True if polygon is None else polygon.covers(point)


def _bounds(row):
    sw_lng, sw_lat, ne_lng, ne_lat = row
    return {"sw_lat": sw_lat, "sw_lng": sw_lng, "ne_lat": ne_lat, "ne_lng": ne_lng}


def _compute(service) -> dict:
    has_route = service.route_geom is not None
    has_area_network = service.service_area_geom is not None
    with connection.cursor() as cur:
        if has_route or has_area_network:
            # ST_Union merges whichever of the two independent geometries are
            # present (primary centerline, traced street network) into one
            # shape before buffering, so the service area covers everything
            # that was actually provided, not just a single line.
            if has_route and has_area_network:
                source_expr = "ST_Union(s.route_geom, s.service_area_geom)"
            elif has_route:
                source_expr = "s.route_geom"
            else:
                source_expr = "s.service_area_geom"
            cur.execute(
                f"""
                WITH s AS (SELECT route_geom, service_area_geom FROM services_service WHERE id = %s),
                     src AS (SELECT ({source_expr})::geography AS g FROM s),
                     area AS (SELECT ST_Buffer(g, %s, 'quad_segs=8')::geometry AS a FROM src),
                     focus AS (SELECT ST_Buffer(g, %s, 'quad_segs=8')::geometry AS f FROM src)
                SELECT ST_AsGeoJSON(ST_SimplifyPreserveTopology(area.a, 0.00002), 6),
                       ST_XMin(focus.f), ST_YMin(focus.f), ST_XMax(focus.f), ST_YMax(focus.f),
                       ST_Y(ST_Centroid(ST_Envelope(area.a))), ST_X(ST_Centroid(ST_Envelope(area.a)))
                FROM area, focus
                """,
                [service.pk, service.service_area_width_m, service.service_area_width_m + service.map_padding_m],
            )
            area_json, *box, center_lat, center_lng = cur.fetchone()
            return {
                "service_area_geojson": json.loads(area_json),
                "bounds": _bounds(box),
                "center": {"lat": center_lat, "lng": center_lng},
            }
        if service.center is not None:
            cur.execute(
                """
                SELECT ST_XMin(b), ST_YMin(b), ST_XMax(b), ST_YMax(b)
                FROM (SELECT ST_Buffer(ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, %s)::geometry AS b) x
                """,
                [service.center.x, service.center.y, CENTER_ONLY_RADIUS_M + service.map_padding_m],
            )
            return {
                "service_area_geojson": None,
                "bounds": _bounds(cur.fetchone()),
                "center": {"lat": service.center.y, "lng": service.center.x},
            }
    return {"service_area_geojson": None, "bounds": None, "center": None}
