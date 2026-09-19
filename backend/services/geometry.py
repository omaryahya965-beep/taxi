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

**The polygon is a persisted, precomputed artifact.** Building it takes seconds
(PostGIS buffer/union), so it is generated exactly when its inputs change
(``Service.save`` -> ``regenerate``; the import commands and admin all go through
save) and stored on the Service row (``area_polygon`` / ``map_derived`` /
``area_inputs_hash``). Runtime reads that stored geometry -- a cache miss, a
Redis flush or a server restart can never trigger a rebuild. A service whose
geometry was never generated is *not ready* and fails clearly
(``service_geometry_not_ready``) instead of silently becoming a multi-second job
inside someone's tap; ``manage.py regenerate_service_geometry`` fixes that.

Passenger and driver apps both consume these values; nothing is hardcoded client-side.
"""

import hashlib
import json

from django.contrib.gis.geos import GEOSGeometry
from django.core.exceptions import ValidationError
from django.db import connection

from common.exceptions import ApiError
from common.geo import SRID_WGS84

# Used for the camera when a service has a center point but no route yet.
CENTER_ONLY_RADIUS_M = 1000

# Bump when the generation SQL/rules change: every stored polygon then reads as
# stale (see regenerate_service_geometry --check) until regenerated.
ALGORITHM_VERSION = "1"

# The Service fields the generated polygon/bounds depend on -- and nothing else.
GEOMETRY_INPUT_FIELDS = ("route_geom", "service_area_geom", "service_area_width_m", "map_padding_m", "center")


def geometry_not_ready():
    return ApiError(
        "service_geometry_not_ready",
        "منطقة الخدمة لهذا الخط غير جاهزة بعد. يرجى المحاولة لاحقاً.",
        503,
    )


def inputs_hash(service) -> str:
    """Fingerprint of everything the generated geometry is derived from."""
    parts = [ALGORITHM_VERSION]
    for name in GEOMETRY_INPUT_FIELDS:
        value = getattr(service, name)
        parts.append(value.ewkt if hasattr(value, "ewkt") else repr(value))
    return hashlib.sha256("".join(parts).encode()).hexdigest()


def is_ready(service) -> bool:
    return bool(service.area_inputs_hash)


def is_stale(service) -> bool:
    return service.area_inputs_hash != inputs_hash(service)


def map_geometry(service) -> dict:
    """``{"service_area_geojson": Polygon|None, "bounds": {...}|None, "center": {...}|None}``
    read from the persisted artifact (no computation)."""
    if not is_ready(service):
        raise geometry_not_ready()
    derived = service.map_derived or {}
    polygon = service.area_polygon
    return {
        "service_area_geojson": json.loads(polygon.geojson) if polygon is not None else None,
        "bounds": derived.get("bounds"),
        "center": derived.get("center"),
    }


def service_area_polygon(service):
    """The service area as a queryable geometry, or ``None`` when undefined.

    Deliberately the *same* polygon ``map_geometry`` hands to the apps: what a
    user sees shaded on the map is exactly what the server tests points
    against, so coverage can never disagree between display and enforcement.
    """
    if not is_ready(service):
        raise geometry_not_ready()
    return service.area_polygon


def covers_point(service, point) -> bool:
    """True when the service area covers ``point``; True when no area is defined."""
    polygon = service_area_polygon(service)
    return True if polygon is None else polygon.covers(point)


def regenerate(service) -> None:
    """Build the polygon/bounds from the service's current in-memory inputs and
    set them on the instance (the caller saves). Slow (seconds) by design: only
    called when inputs changed -- never from a user-facing request path."""
    built = _compute(service)
    polygon = None
    if built["service_area_geojson"] is not None:
        polygon = GEOSGeometry(json.dumps(built["service_area_geojson"]), srid=SRID_WGS84)
        if not polygon.valid or polygon.geom_type not in ("Polygon", "MultiPolygon"):
            raise ValidationError("تعذّر توليد منطقة خدمة صالحة من الشبكة المدخلة")
    service.area_polygon = polygon
    service.map_derived = {"bounds": built["bounds"], "center": built["center"]}
    service.area_inputs_hash = inputs_hash(service)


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
            # Inputs come from the instance being saved, not from the table:
            # at save time the row may not be written yet / still holds old values.
            src_params = []
            if has_route and has_area_network:
                source_expr = "ST_Union(ST_GeomFromEWKB(%s), ST_GeomFromEWKB(%s))"
                src_params = [bytes(service.route_geom.ewkb), bytes(service.service_area_geom.ewkb)]
            elif has_route:
                source_expr = "ST_GeomFromEWKB(%s)"
                src_params = [bytes(service.route_geom.ewkb)]
            else:
                source_expr = "ST_GeomFromEWKB(%s)"
                src_params = [bytes(service.service_area_geom.ewkb)]
            cur.execute(
                f"""
                WITH src AS (SELECT ({source_expr})::geography AS g),
                     area AS (SELECT ST_Buffer(g, %s, 'quad_segs=8')::geometry AS a FROM src),
                     focus AS (SELECT ST_Buffer(g, %s, 'quad_segs=8')::geometry AS f FROM src)
                SELECT ST_AsGeoJSON(ST_SimplifyPreserveTopology(area.a, 0.00002), 6),
                       ST_XMin(focus.f), ST_YMin(focus.f), ST_XMax(focus.f), ST_YMax(focus.f),
                       ST_Y(ST_Centroid(ST_Envelope(area.a))), ST_X(ST_Centroid(ST_Envelope(area.a)))
                FROM area, focus
                """,
                [*src_params, service.service_area_width_m, service.service_area_width_m + service.map_padding_m],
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
