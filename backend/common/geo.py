import math

from django.contrib.gis.geos import Point, Polygon

from .exceptions import Errors

SRID_WGS84 = 4326


def make_point(latitude, longitude) -> Point:
    """Validate raw client coordinates and build an exact WGS84 Point.

    Coordinates are stored exactly as received; no rounding is applied.
    """
    try:
        lat = float(latitude)
        lng = float(longitude)
    except (TypeError, ValueError):
        raise Errors.invalid_coordinates()
    if not (math.isfinite(lat) and math.isfinite(lng)):
        raise Errors.invalid_coordinates()
    if not (-90.0 <= lat <= 90.0 and -180.0 <= lng <= 180.0):
        raise Errors.invalid_coordinates()
    # (0, 0) is what broken GPS stacks report; it is never a real pickup here.
    if lat == 0.0 and lng == 0.0:
        raise Errors.invalid_coordinates()
    return Point(lng, lat, srid=SRID_WGS84)


def bbox_polygon(sw_lng, sw_lat, ne_lng, ne_lat) -> Polygon:
    sw = make_point(sw_lat, sw_lng)
    ne = make_point(ne_lat, ne_lng)
    if sw.x > ne.x or sw.y > ne.y:
        raise Errors.invalid_coordinates()
    poly = Polygon.from_bbox((sw.x, sw.y, ne.x, ne.y))
    poly.srid = SRID_WGS84
    return poly


def parse_bbox(raw: str | None) -> Polygon | None:
    """Parse ``sw_lng,sw_lat,ne_lng,ne_lat`` query values."""
    if not raw:
        return None
    parts = raw.split(",")
    if len(parts) != 4:
        raise Errors.invalid_coordinates()
    return bbox_polygon(*parts)
