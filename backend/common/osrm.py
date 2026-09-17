"""Minimal OSRM HTTP client (OpenStreetMap road routing).

Used for two unrelated purposes that never share data:
* the fixed SERVICE route build (services/routing.py, operator tooling), and
* dynamic PICKUP routes driver → passenger (navigation/pickup.py).
"""

from dataclasses import dataclass

import requests
from django.conf import settings
from django.contrib.gis.geos import LineString

from .geo import SRID_WGS84


class OsrmError(Exception):
    pass


@dataclass(frozen=True)
class OsrmRoute:
    line: LineString
    distance_m: float
    duration_s: float


def parse_route_response(payload) -> OsrmRoute:
    """Map an OSRM /route response (geometries=geojson) to an OsrmRoute."""
    if not isinstance(payload, dict) or payload.get("code") != "Ok" or not payload.get("routes"):
        code = payload.get("code") if isinstance(payload, dict) else None
        raise OsrmError(f"OSRM returned {code}")
    route = payload["routes"][0]
    geometry = route.get("geometry") or {}
    coords = geometry.get("coordinates") or []
    if geometry.get("type") != "LineString" or len(coords) < 2:
        raise OsrmError("OSRM route has no usable geometry")
    try:
        line = LineString([(float(c[0]), float(c[1])) for c in coords], srid=SRID_WGS84)
        return OsrmRoute(line=line, distance_m=float(route["distance"]), duration_s=float(route["duration"]))
    except (KeyError, TypeError, ValueError, IndexError) as exc:
        raise OsrmError(f"malformed OSRM route: {exc}") from exc


@dataclass(frozen=True)
class OsrmLeg:
    duration_s: float | None
    distance_m: float | None


def table(origins, destination, *, base_url: str | None = None, timeout: float = 10.0) -> list[OsrmLeg]:
    """Road duration/distance from each origin to one destination, in a single request.

    ``origins`` and ``destination`` are ``(lng, lat)``. One OSRM /table call
    replaces N /route calls when comparing candidate drivers. Entries OSRM
    cannot connect come back with ``None`` values rather than failing the call.
    """
    if not origins:
        return []
    base = (base_url or settings.OSRM_BASE_URL).rstrip("/")
    points = list(origins) + [destination]
    path = ";".join(f"{lng:.7f},{lat:.7f}" for lng, lat in points)
    params = {
        "sources": ";".join(str(i) for i in range(len(origins))),
        "destinations": str(len(origins)),
        "annotations": "duration,distance",
    }
    try:
        response = requests.get(
            f"{base}/table/v1/driving/{path}",
            params=params,
            timeout=timeout,
            headers={"User-Agent": "taxi-service-map/1.0"},
        )
    except requests.RequestException as exc:
        raise OsrmError(f"OSRM table request failed: {exc}") from exc
    if response.status_code != 200:
        raise OsrmError(f"OSRM table HTTP {response.status_code}")
    try:
        payload = response.json()
    except ValueError as exc:
        raise OsrmError("OSRM table returned invalid JSON") from exc
    return parse_table_response(payload, len(origins))


def parse_table_response(payload, origin_count: int) -> list[OsrmLeg]:
    if not isinstance(payload, dict) or payload.get("code") != "Ok":
        code = payload.get("code") if isinstance(payload, dict) else None
        raise OsrmError(f"OSRM table returned {code}")
    durations = payload.get("durations") or []
    distances = payload.get("distances") or []
    if len(durations) < origin_count:
        raise OsrmError("OSRM table returned fewer rows than origins")

    def cell(matrix, index):
        try:
            value = matrix[index][0]
        except (IndexError, TypeError):
            return None
        return float(value) if isinstance(value, (int, float)) else None

    return [OsrmLeg(duration_s=cell(durations, i), distance_m=cell(distances, i)) for i in range(origin_count)]


def route(coordinates, *, base_url: str | None = None, timeout: float = 10.0, continue_straight: bool = True) -> OsrmRoute:
    """Driving route through ``coordinates`` given as ``[(lng, lat), ...]``."""
    if len(coordinates) < 2:
        raise OsrmError("at least two coordinates are required")
    base = (base_url or settings.OSRM_BASE_URL).rstrip("/")
    path = ";".join(f"{lng:.7f},{lat:.7f}" for lng, lat in coordinates)
    params = {
        "overview": "full",
        "geometries": "geojson",
        "steps": "false",
        "continue_straight": "true" if continue_straight else "false",
    }
    try:
        response = requests.get(
            f"{base}/route/v1/driving/{path}",
            params=params,
            timeout=timeout,
            headers={"User-Agent": "taxi-service-map/1.0"},
        )
    except requests.RequestException as exc:
        raise OsrmError(f"OSRM request failed: {exc}") from exc
    if response.status_code != 200:
        raise OsrmError(f"OSRM HTTP {response.status_code}")
    try:
        payload = response.json()
    except ValueError as exc:
        raise OsrmError("OSRM returned invalid JSON") from exc
    return parse_route_response(payload)
