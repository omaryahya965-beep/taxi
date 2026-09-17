"""Road-following route geometry from OpenStreetMap data via OSRM.

The service route must follow the real road the service cars drive, so it is
built from an ordered list of *mandatory* waypoints (start, every junction the
line must pass, end). Routing only between the two endpoints can pick a
different road and is rejected.
"""

import json
from dataclasses import dataclass

from django.contrib.gis.geos import GEOSGeometry, LineString, MultiLineString

from common import osrm
from common.exceptions import ApiError
from common.geo import SRID_WGS84, make_point


class RouteBuildError(Exception):
    pass


@dataclass(frozen=True)
class Waypoint:
    name: str
    lat: float
    lng: float

    def as_dict(self):
        return {"name": self.name, "lat": self.lat, "lng": self.lng}


@dataclass(frozen=True)
class RouteResult:
    line: LineString
    distance_m: float
    duration_s: float
    waypoints: list[Waypoint]


def parse_waypoints(raw, *, min_points: int = 3) -> list[Waypoint]:
    """Parse ``[{"name", "lat", "lng"}, ...]``.

    ``min_points`` defaults to 3 so at least one intermediate waypoint pins the
    road choice; pass 2 only for a route that genuinely has a single road.
    """
    if not isinstance(raw, list):
        raise RouteBuildError("waypoints must be a JSON list")
    waypoints = []
    for index, item in enumerate(raw):
        if not isinstance(item, dict) or "lat" not in item or "lng" not in item:
            raise RouteBuildError(f"waypoint #{index} needs lat and lng")
        point = make_point(item["lat"], item["lng"])
        waypoints.append(Waypoint(name=str(item.get("name") or f"#{index}"), lat=point.y, lng=point.x))
    if len(waypoints) < min_points:
        raise RouteBuildError(
            f"at least {min_points} waypoints are required (start, mandatory junctions, end); "
            "two endpoints alone can route along a different road"
        )
    return waypoints


def build_route_osrm(waypoints: list[Waypoint], *, base_url: str | None = None, timeout: float = 20.0) -> RouteResult:
    try:
        result = osrm.route([(w.lng, w.lat) for w in waypoints], base_url=base_url, timeout=timeout)
    except osrm.OsrmError as exc:
        raise RouteBuildError(str(exc)) from exc
    return RouteResult(line=result.line, distance_m=result.distance_m, duration_s=result.duration_s, waypoints=waypoints)


def geojson_to_linestring(data) -> LineString:
    """Accept a LineString geometry, a Feature, or a FeatureCollection with one LineString."""
    if isinstance(data, str):
        try:
            data = json.loads(data)
        except json.JSONDecodeError as exc:
            raise RouteBuildError(f"invalid GeoJSON: {exc}") from exc
    if not isinstance(data, dict):
        raise RouteBuildError("GeoJSON must be an object")
    if data.get("type") == "FeatureCollection":
        lines = [f.get("geometry") for f in data.get("features", []) if (f.get("geometry") or {}).get("type") == "LineString"]
        if len(lines) != 1:
            raise RouteBuildError("FeatureCollection must contain exactly one LineString feature")
        data = lines[0]
    elif data.get("type") == "Feature":
        data = data.get("geometry") or {}
    if data.get("type") != "LineString":
        raise RouteBuildError("geometry must be a LineString")

    geom = GEOSGeometry(json.dumps(data), srid=SRID_WGS84)
    if len(geom.coords) < 2:
        raise RouteBuildError("LineString needs at least 2 coordinates")
    try:
        for lng, lat, *_ in geom.coords:
            make_point(lat, lng)
    except ApiError as exc:
        raise RouteBuildError(f"invalid coordinates: {exc.message}") from exc
    return LineString([(c[0], c[1]) for c in geom.coords], srid=SRID_WGS84)


def _extract_linestrings(geom: dict | None) -> list[LineString]:
    geom = geom or {}
    t = geom.get("type")
    if t == "LineString":
        coords = geom.get("coordinates") or []
        if len(coords) < 2:
            return []
        return [LineString([(c[0], c[1]) for c in coords], srid=SRID_WGS84)]
    if t == "MultiLineString":
        lines = []
        for coords in geom.get("coordinates") or []:
            if len(coords) >= 2:
                lines.append(LineString([(c[0], c[1]) for c in coords], srid=SRID_WGS84))
        return lines
    if t == "GeometryCollection":
        lines = []
        for g in geom.get("geometries") or []:
            lines.extend(_extract_linestrings(g))
        return lines
    return []


def geojson_to_multilinestring(data) -> MultiLineString:
    """Accept a MultiLineString, or a Feature/FeatureCollection of LineString(s).

    Natural workflow for a covered-streets service area: trace every covered
    street as its own LineString in geojson.io (or similar), export the
    FeatureCollection, and paste it in as-is -- no need to merge them by hand.
    """
    if isinstance(data, str):
        try:
            data = json.loads(data)
        except json.JSONDecodeError as exc:
            raise RouteBuildError(f"invalid GeoJSON: {exc}") from exc
    if not isinstance(data, dict):
        raise RouteBuildError("GeoJSON must be an object")

    lines: list[LineString] = []
    if data.get("type") == "FeatureCollection":
        for feature in data.get("features", []):
            lines.extend(_extract_linestrings(feature.get("geometry")))
    elif data.get("type") == "Feature":
        lines.extend(_extract_linestrings(data.get("geometry")))
    else:
        lines.extend(_extract_linestrings(data))

    if not lines:
        raise RouteBuildError("no usable LineString found (need at least one covered street, 2+ coordinates each)")

    multi = MultiLineString(lines, srid=SRID_WGS84)
    try:
        for line in multi:
            for lng, lat in line.coords:
                make_point(lat, lng)
    except ApiError as exc:
        raise RouteBuildError(f"invalid coordinates: {exc.message}") from exc
    return multi


def linestring_to_feature(line: LineString, properties: dict | None = None) -> dict:
    return {
        "type": "Feature",
        "properties": properties or {},
        "geometry": {"type": "LineString", "coordinates": [[x, y] for x, y in line.coords]},
    }
