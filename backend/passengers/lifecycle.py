"""Passenger presence state machine.

    WAITING (= active presence) ──▶ CANCELLED
                                 └─▶ EXPIRED

A passenger becomes visible to drivers by pressing "أنا هون" (WAITING) and
stops being visible by cancelling or expiring. There is no driver assignment,
offer, or pickup concept -- see docs/DISPATCH.md for the retired dispatch
subsystem this replaced.

Every transition runs in a transaction with row locks and publishes its
realtime event only after commit.
"""

import logging
from datetime import timedelta

from django.db import IntegrityError, transaction
from django.utils import timezone

from common.choices import validate_direction
from common.exceptions import ApiError, Errors
from common.geo import make_point
from drivers.models import Driver
from drivers.shift import get_driver
from realtime.groups import guest_group, passengers_group, user_group
from realtime.publisher import EventType, Topic, publish_event
from services.geometry import covers_point, service_area_polygon
from services.models import Service

from .models import ACTIVE_STATUSES, GuestPassenger, PassengerRequest, RequestStatus
from .serializers import DriverViewRequestSerializer, OwnerRequestSerializer

logger = logging.getLogger(__name__)


# --- events -------------------------------------------------------------------


def _publish(req: PassengerRequest, event_type: str, *, reason: str | None = None):
    """Broadcast one transition to the partition's drivers and to the owning passenger."""
    common = dict(event_type=event_type, service_id=req.service_id, direction=req.direction, reason=reason)
    if event_type == EventType.PASSENGER_REMOVED:
        # Clients only need to know which marker to drop.
        removal = {"id": str(req.id), "status": req.status, "updated_at": req.updated_at.isoformat()}
        driver_data = owner_data = removal
    else:
        driver_data = DriverViewRequestSerializer(req).data
        owner_data = OwnerRequestSerializer(req).data
    publish_event(passengers_group(req.service_id, req.direction), topic=Topic.PASSENGERS, data=driver_data, **common)
    publish_event(guest_group(req.passenger_id), topic=Topic.MY_REQUESTS, data=owner_data, **common)
    if event_type != EventType.PASSENGER_REMOVED and req.status == RequestStatus.WAITING:
        _broadcast_waiting_location(req, event_type, reason)


def _eligible_viewer_drivers(req: PassengerRequest):
    """Drivers who may see exactly where a WAITING passenger is: on shift,
    same service/direction, physically inside the service area. Every driver
    who matches this sees the real point -- there is no further "assigned" or
    "offer holder" distinction in the presence-only product.
    """
    polygon = service_area_polygon(req.service)
    qs = Driver.objects.on_shift().filter(service_id=req.service_id, direction=req.direction)
    if polygon is not None:
        qs = qs.filter(location__coveredby=polygon)
    return qs.only("id", "user_id")


def _broadcast_waiting_location(req: PassengerRequest, event_type: str, reason: str | None):
    """Send the exact point individually to every currently-eligible driver.

    The shared partition group cannot vary its payload per member, so it is
    always sent without a location (see ``_publish`` above and
    ``DriverViewRequestSerializer._location_visible``); this is the actual
    delivery mechanism for "every eligible driver sees the marker".
    """
    for driver in _eligible_viewer_drivers(req):
        context = {"viewer_driver_id": driver.id, "viewer_in_area": True}
        publish_event(
            user_group(driver.user_id),
            topic=Topic.PASSENGERS,
            event_type=event_type,
            service_id=req.service_id,
            direction=req.direction,
            data=DriverViewRequestSerializer(req, context=context).data,
            reason=reason,
        )


def _expire_locked(req: PassengerRequest, now=None):
    req.status = RequestStatus.EXPIRED
    req.expired_at = now or timezone.now()
    req.save(update_fields=["status", "expired_at", "updated_at"])
    _publish(req, EventType.PASSENGER_REMOVED, reason="expired")


# --- corridor -----------------------------------------------------------------


def corridor_distance_m(service_id, point) -> float | None:
    """Geodesic distance in metres from a point to the service route (PostGIS geography)."""
    from django.db import connection

    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT ST_Distance(ST_SetSRID(ST_MakePoint(%s, %s), 4326)::geography, route_geom::geography)
            FROM services_service WHERE id = %s AND route_geom IS NOT NULL
            """,
            [point.x, point.y, service_id],
        )
        row = cursor.fetchone()
    return None if row is None else float(row[0])


def _check_corridor(service: Service, point):
    if not (service.corridor_validation_enabled and service.route_verified and service.route_geom is not None):
        return
    distance = corridor_distance_m(service.pk, point)
    if distance is not None and distance > service.corridor_width_m:
        raise Errors.outside_corridor(distance, service.corridor_width_m)


def _check_service_area(service: Service, point):
    """Validate against the drawn service-area polygon.

    Independent of the centerline corridor above: this is the shaded zone both
    apps render, so a passenger is refused exactly when they are outside what
    they can see. Off until the area shape has been verified visually.
    """
    if not service.area_validation_enabled:
        return
    if not covers_point(service, point):
        raise Errors.outside_service_area()


# --- passenger actions --------------------------------------------------------


def wait_here(guest: GuestPassenger, *, service_id, direction, latitude, longitude) -> tuple[PassengerRequest, bool]:
    """Idempotent "أنا هون". Returns (request, created).

    * no active presence → create WAITING
    * already WAITING     → refresh exact location and expiry
    """
    validate_direction(direction)
    point = make_point(latitude, longitude)
    service = Service.objects.active().filter(pk=service_id).first()
    if service is None:
        raise Errors.service_not_found()
    _check_corridor(service, point)
    _check_service_area(service, point)

    for _attempt in range(3):
        try:
            with transaction.atomic():
                now = timezone.now()
                existing = (
                    PassengerRequest.objects.select_for_update()
                    .filter(passenger=guest, service=service, direction=direction, status__in=ACTIVE_STATUSES)
                    .first()
                )
                if existing is not None and existing.expires_at <= now:
                    _expire_locked(existing, now)
                    existing = None

                ttl = timedelta(minutes=service.request_ttl_min)
                if existing is not None:
                    existing.location = point
                    existing.expires_at = now + ttl
                    existing.save(update_fields=["location", "expires_at", "updated_at"])
                    _publish(existing, EventType.PASSENGER_UPDATED)
                    return existing, False

                created = PassengerRequest.objects.create(
                    passenger=guest,
                    service=service,
                    direction=direction,
                    location=point,
                    status=RequestStatus.WAITING,
                    expires_at=now + ttl,
                )
                _publish(created, EventType.PASSENGER_ADDED)
                created.service = service
                return created, True
        except IntegrityError:
            # A concurrent "أنا هون" from the same passenger inserted first; loop and return it.
            logger.info("wait_here unique race for guest %s; retrying", guest.pk)
    raise ApiError("conflict", "حاول مرة أخرى", 409)


def cancel_request(guest: GuestPassenger, request_id) -> PassengerRequest:
    outcome = None
    with transaction.atomic():
        req = PassengerRequest.objects.select_for_update().filter(pk=request_id, passenger=guest).first()
        if req is None:
            raise Errors.request_not_found()
        now = timezone.now()
        if req.status == RequestStatus.CANCELLED:
            return req  # idempotent retry
        if req.status in ACTIVE_STATUSES and req.expires_at <= now:
            _expire_locked(req, now)
            outcome = "expired"
        elif req.status not in ACTIVE_STATUSES:
            outcome = "invalid"
        else:
            req.status = RequestStatus.CANCELLED
            req.cancelled_at = now
            req.save(update_fields=["status", "cancelled_at", "updated_at"])
            _publish(req, EventType.PASSENGER_REMOVED, reason="cancelled")
            return req
    # Raised after commit so the expiry transition above is persisted.
    if outcome == "expired":
        raise Errors.request_expired()
    raise Errors.invalid_transition(req.status)


def current_request(guest: GuestPassenger, *, service_id, direction=None) -> PassengerRequest | None:
    qs = PassengerRequest.objects.active().filter(passenger=guest, service_id=service_id)
    if direction:
        qs = qs.filter(direction=direction)
    return qs.order_by("-updated_at").first()


# --- driver read side -----------------------------------------------------------


def driver_snapshot(user, *, bbox=None):
    """Authoritative active passenger presence for the driver's own partition.

    Returns ``(driver, requests)``; ``driver.viewer_in_area`` (set here) tells
    the view whether this driver may see WAITING passengers' exact points at
    all (see ``DriverViewRequestSerializer._location_visible``). Every driver
    who matches the partition sees every active passenger -- there is no
    assignment/ownership concept in the presence-only product.
    """
    driver = get_driver(user)
    if not driver.is_on_shift:
        return driver, []
    driver.service = Service.objects.get(pk=driver.service_id)
    qs = PassengerRequest.objects.active().in_partition(driver.service_id, driver.direction).filter(
        status=RequestStatus.WAITING
    )
    # Out-of-area requests are never sent to the client and then hidden there:
    # the server is the only thing that decides what is inside the service area.
    polygon = service_area_polygon(driver.service)
    if polygon is not None:
        qs = qs.filter(location__coveredby=polygon)
    driver.viewer_in_area = polygon is None or (driver.location is not None and polygon.covers(driver.location))
    if bbox is not None:
        qs = qs.filter(location__intersects=bbox)
    return driver, list(qs.order_by("created_at")[:1000])


# --- scheduled jobs -----------------------------------------------------------


def expire_due_requests(batch_size: int = 500) -> int:
    """Expire WAITING presence past ``expires_at`` and broadcast removal."""
    total = 0
    while True:
        now = timezone.now()
        with transaction.atomic():
            rows = list(
                PassengerRequest.objects.select_for_update(skip_locked=True)
                .filter(status__in=ACTIVE_STATUSES, expires_at__lte=now)
                .order_by("expires_at")
                .only("id", "passenger_id", "service_id", "direction", "status", "expires_at", "updated_at")[
                    :batch_size
                ]
            )
            for req in rows:
                _expire_locked(req, now)
        total += len(rows)
        if len(rows) < batch_size:
            return total
