"""PICKUP route: dynamic road route from the acknowledging driver to the passenger.

Kept strictly separate from the fixed SERVICE route (Service.route_geom). Nothing
here is stored: routes are computed on demand from server-side positions and
cached briefly, and they only exist while a request is ACKNOWLEDGED.

Authorization (all derived server-side, never from client-supplied coordinates):
* driver:    must be the driver who acknowledged the request, on shift, in the
             request's service + direction partition;
* passenger: must own the request.
"""

import logging
from dataclasses import dataclass
from datetime import datetime, timedelta

from django.conf import settings
from django.core.cache import cache
from django.utils import timezone
from rest_framework import status

from common import osrm
from common.exceptions import ApiError, Errors
from common.permissions import is_driver
from drivers.shift import get_driver
from passengers.models import PassengerRequest, RequestStatus

logger = logging.getLogger(__name__)

# ~15 m grid for the cache key: nearby origins share one OSRM result.
_ORIGIN_GRID_DEG = 0.00015


@dataclass(frozen=True)
class PickupRoute:
    request_id: str
    coordinates: list  # [[lng, lat], ...]
    distance_m: float
    duration_s: float
    origin: tuple  # (lat, lng) driver position used
    destination: tuple  # (lat, lng) passenger waiting point
    generated_at: datetime

    def as_dict(self):
        return {
            "request_id": self.request_id,
            "geometry": {"type": "LineString", "coordinates": self.coordinates},
            "distance_m": round(self.distance_m, 1),
            "duration_s": round(self.duration_s, 1),
            "origin": {"lat": self.origin[0], "lng": self.origin[1]},
            "destination": {"lat": self.destination[0], "lng": self.destination[1]},
            "generated_at": self.generated_at.isoformat(),
        }


def routing_unavailable():
    return ApiError(
        "routing_unavailable",
        "تعذر تحديث مسار الوصول",
        status.HTTP_503_SERVICE_UNAVAILABLE,
    )


def driver_location_unavailable():
    return ApiError(
        "driver_location_unavailable",
        "موقع السائق غير متوفر حالياً",
        status.HTTP_409_CONFLICT,
    )


def request_not_acknowledged():
    return ApiError(
        "request_not_acknowledged",
        "لم يقبل أي سائق هذا الطلب بعد",
        status.HTTP_409_CONFLICT,
    )


def _authorized_request(request, request_id) -> PassengerRequest:
    """Load the request if the caller may see its pickup route, else raise."""
    req = PassengerRequest.objects.select_related("acknowledged_by").filter(pk=request_id).first()

    if is_driver(request):
        driver = get_driver(request.user)
        in_partition = req is not None and req.service_id == driver.service_id and req.direction == driver.direction
        if req is None or not driver.is_on_shift or not in_partition:
            # Do not reveal requests outside the driver's own active partition.
            raise Errors.request_not_found()
        if req.acknowledged_by_id != driver.id:
            if req.status == RequestStatus.ACKNOWLEDGED:
                raise Errors.not_request_driver()
            raise request_not_acknowledged() if req.status == RequestStatus.WAITING else Errors.invalid_transition(req.status)
    else:
        if req is None or req.passenger_id != request.auth.pk:
            raise Errors.request_not_found()

    if req.status == RequestStatus.WAITING:
        raise request_not_acknowledged()
    if req.status != RequestStatus.ACKNOWLEDGED:
        raise Errors.invalid_transition(req.status)
    if req.expires_at <= timezone.now():
        raise Errors.request_expired()
    return req


def pickup_route(request, request_id) -> PickupRoute:
    req = _authorized_request(request, request_id)
    driver = req.acknowledged_by
    max_age = timedelta(seconds=settings.NAVIGATION["DRIVER_LOCATION_MAX_AGE_SECONDS"])
    if driver is None or driver.location is None or driver.last_seen is None or timezone.now() - driver.last_seen > max_age:
        raise driver_location_unavailable()

    origin = (driver.location.y, driver.location.x)
    destination = (req.location.y, req.location.x)
    key = "pickup-route:{}:{}:{}:{}".format(
        req.pk,
        driver.pk,
        round(origin[0] / _ORIGIN_GRID_DEG),
        round(origin[1] / _ORIGIN_GRID_DEG),
    )
    cached = cache.get(key)
    if cached is not None:
        return cached

    try:
        result = osrm.route(
            [(origin[1], origin[0]), (destination[1], destination[0])],
            base_url=settings.NAVIGATION["OSRM_BASE_URL"],
            timeout=settings.NAVIGATION["OSRM_TIMEOUT_SECONDS"],
            continue_straight=False,
        )
    except osrm.OsrmError as exc:
        # Routing is advisory: the request state is never touched on failure.
        logger.warning("pickup route failed for request %s: %s", req.pk, exc)
        raise routing_unavailable()

    route = PickupRoute(
        request_id=str(req.pk),
        coordinates=[[x, y] for x, y in result.line.coords],
        distance_m=result.distance_m,
        duration_s=result.duration_s,
        origin=origin,
        destination=destination,
        generated_at=timezone.now(),
    )
    cache.set(key, route, settings.NAVIGATION["PICKUP_ROUTE_CACHE_SECONDS"])
    return route
