"""Passenger request state machine.

    WAITING ──▶ ACKNOWLEDGED ──▶ PICKED_UP
       │             │
       ├──▶ CANCELLED ◀┤
       └──▶ EXPIRED  ◀─┘

Every transition runs in a transaction with row locks and publishes its
realtime event only after commit. Lock order is always Driver → PassengerRequest.
"""

import logging
from datetime import timedelta

from django.db import IntegrityError, connection, models, transaction
from django.utils import timezone

from common.choices import validate_direction
from common.exceptions import ApiError, Errors
from common.geo import make_point
from dispatch import service as dispatch_service
from drivers.models import DriverStatus
from drivers.shift import get_driver, publish_driver_updated
from realtime.groups import guest_group, passengers_group
from realtime.publisher import EventType, Topic, publish_event
from services.geometry import covers_point, service_area_polygon
from services.models import Service

from .models import ACTIVE_STATUSES, GuestPassenger, PassengerRequest, RequestStatus
from .serializers import DriverViewRequestSerializer, OwnerRequestSerializer

logger = logging.getLogger(__name__)


# --- events -------------------------------------------------------------------


_REMOVAL_EVENTS = (EventType.PASSENGER_REMOVED, EventType.PASSENGER_PICKED_UP)


def _publish(req: PassengerRequest, event_type: str, *, reason: str | None = None):
    """Broadcast one transition to the partition's drivers and to the owning passenger."""
    common = dict(event_type=event_type, service_id=req.service_id, direction=req.direction, reason=reason)
    if event_type in _REMOVAL_EVENTS:
        # Clients only need to know which marker to drop.
        removal = {"id": str(req.id), "status": req.status, "updated_at": req.updated_at.isoformat()}
        driver_data = owner_data = removal
    else:
        driver_data = DriverViewRequestSerializer(req).data
        owner_data = OwnerRequestSerializer(req).data
    publish_event(passengers_group(req.service_id, req.direction), topic=Topic.PASSENGERS, data=driver_data, **common)
    publish_event(guest_group(req.passenger_id), topic=Topic.MY_REQUESTS, data=owner_data, **common)


def _expire_locked(req: PassengerRequest, now=None):
    req.status = RequestStatus.EXPIRED
    req.expired_at = now or timezone.now()
    req.save(update_fields=["status", "expired_at", "updated_at"])
    dispatch_service.cancel_offers(req, "expired")
    _publish(req, EventType.PASSENGER_REMOVED, reason="expired")


# --- corridor -----------------------------------------------------------------


def corridor_distance_m(service_id, point) -> float | None:
    """Geodesic distance in metres from a point to the service route (PostGIS geography)."""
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

    * no active request → create WAITING
    * WAITING           → refresh exact location and expiry
    * ACKNOWLEDGED      → returned unchanged (never reset to WAITING)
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

                if existing is not None and existing.status == RequestStatus.ACKNOWLEDGED:
                    return existing, False

                ttl = timedelta(minutes=service.request_ttl_min)
                if existing is not None:
                    existing.location = point
                    existing.expires_at = now + ttl
                    existing.save(update_fields=["location", "expires_at", "updated_at"])
                    _publish(existing, EventType.PASSENGER_UPDATED)
                    # The broadcast above never carries a location; the driver
                    # holding the offer (if any) still needs the refreshed point.
                    dispatch_service.notify_holder_of_request_update(existing)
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
            # Outside the transaction on purpose: ranking candidates calls OSRM
            # over HTTP, which must never happen while holding a row lock, and
            # a rolled-back request must never be dispatched.
            dispatch_service.start_dispatch(created)
            return created, True
        except IntegrityError:
            # A concurrent "أنا هون" from the same passenger inserted first; loop and return it.
            logger.info("wait_here unique race for guest %s; retrying", guest.pk)
    raise ApiError("conflict", "حاول مرة أخرى", 409)


def cancel_request(guest: GuestPassenger, request_id) -> PassengerRequest:
    outcome = None
    with transaction.atomic():
        req = (
            PassengerRequest.objects.select_for_update(of=("self",))
            .select_related("acknowledged_by")
            .filter(pk=request_id, passenger=guest)
            .first()
        )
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
            dispatch_service.cancel_offers(req, "cancelled")
            _publish(req, EventType.PASSENGER_REMOVED, reason="cancelled")
            return req
    # Raised after commit so the expiry transition above is persisted.
    if outcome == "expired":
        raise Errors.request_expired()
    raise Errors.invalid_transition(req.status)


def current_request(guest: GuestPassenger, *, service_id, direction=None) -> PassengerRequest | None:
    qs = PassengerRequest.objects.active().select_related("acknowledged_by").filter(passenger=guest, service_id=service_id)
    if direction:
        qs = qs.filter(direction=direction)
    return qs.order_by("-updated_at").first()


# --- driver actions -----------------------------------------------------------


def acknowledge_request(user, request_id) -> PassengerRequest:
    """Atomic claim: exactly one driver can move a request WAITING → ACKNOWLEDGED."""
    outcome = None
    with transaction.atomic():
        driver = get_driver(user, for_update=True)
        if not driver.is_on_shift:
            raise Errors.driver_not_active()
        # Row lock: a concurrent claimer blocks here until the first commits,
        # then re-reads the row and sees it is no longer WAITING.
        req = (
            PassengerRequest.objects.select_for_update()
            .filter(pk=request_id, service_id=driver.service_id, direction=driver.direction)
            .first()
        )
        if req is None:
            raise Errors.request_not_found()
        now = timezone.now()
        if req.status == RequestStatus.ACKNOWLEDGED and req.acknowledged_by_id == driver.id:
            return req  # idempotent retry by the same driver
        if req.status == RequestStatus.ACKNOWLEDGED:
            outcome = "taken"
        elif req.status == RequestStatus.WAITING and req.expires_at <= now:
            _expire_locked(req, now)
            outcome = "expired"
        elif req.status != RequestStatus.WAITING:
            outcome = "invalid"
        else:
            # Dispatch decides who may claim: the request is offered to exactly
            # one driver at a time, so a second driver racing the same passenger
            # is refused here, not merely hidden in the app.
            offer = dispatch_service.pending_offer_for(req, driver)
            if offer is None:
                outcome = "not_offered"
            else:
                service = Service.objects.only("ack_ttl_min").get(pk=req.service_id)
                req.status = RequestStatus.ACKNOWLEDGED
                req.acknowledged_by = driver
                req.acknowledged_at = now
                req.expires_at = max(req.expires_at, now + timedelta(minutes=service.ack_ttl_min))
                req.save(update_fields=["status", "acknowledged_by", "acknowledged_at", "expires_at", "updated_at"])
                dispatch_service.mark_accepted(offer)
                _publish(req, EventType.PASSENGER_ACKNOWLEDGED)
                return req
    if outcome == "not_offered":
        raise Errors.not_offered()
    if outcome == "taken":
        raise Errors.already_acknowledged()
    if outcome == "expired":
        raise Errors.request_expired()
    raise Errors.invalid_transition(req.status)


def pickup_request(user, request_id) -> PassengerRequest:
    with transaction.atomic():
        driver = get_driver(user, for_update=True)
        req = PassengerRequest.objects.select_for_update().filter(pk=request_id).first()
        visible = req is not None and (
            req.acknowledged_by_id == driver.id
            or (req.service_id == driver.service_id and req.direction == driver.direction)
        )
        if not visible:
            raise Errors.request_not_found()
        if req.status == RequestStatus.PICKED_UP and req.acknowledged_by_id == driver.id:
            return req  # idempotent retry
        if req.status == RequestStatus.ACKNOWLEDGED and req.acknowledged_by_id != driver.id:
            raise Errors.not_request_driver()
        if req.status != RequestStatus.ACKNOWLEDGED:
            raise Errors.invalid_transition(req.status)

        now = timezone.now()
        req.status = RequestStatus.PICKED_UP
        req.picked_up_at = now
        req.save(update_fields=["status", "picked_up_at", "updated_at"])
        dispatch_service.cancel_offers(req, "picked_up")
        _publish(req, EventType.PASSENGER_PICKED_UP)

        driver.available_seats = max(driver.available_seats - 1, 0)
        if driver.status != DriverStatus.OFFLINE:
            driver.status = driver.status_for_seats()
        driver.save(update_fields=["available_seats", "status", "updated_at"])
        if driver.is_on_shift:
            publish_driver_updated(driver)
        return req


def driver_snapshot(user, *, bbox=None):
    """Authoritative active requests for the driver's own partition (server-derived)."""
    driver = get_driver(user)
    if not driver.is_on_shift:
        return driver, []
    driver.service = Service.objects.get(pk=driver.service_id)
    qs = PassengerRequest.objects.active().in_partition(driver.service_id, driver.direction)
    # Out-of-area requests are never sent to the client and then hidden there:
    # the server is the only thing that decides what is inside the service area.
    polygon = service_area_polygon(driver.service)
    if polygon is not None:
        qs = qs.filter(location__coveredby=polygon)
    if bbox is not None:
        qs = qs.filter(location__intersects=bbox)
    # One Exists() per row, not a query per row: whether *some* driver holds a
    # live offer for it (never which one -- see DriverViewRequestSerializer),
    # and separately whether *this* driver is that holder (which gates
    # whether their own exact pickup point may be revealed to them).
    from dispatch.models import DriverOffer, OfferStatus

    qs = qs.annotate(
        has_pending_offer=models.Exists(
            DriverOffer.objects.filter(
                request=models.OuterRef("pk"), status=OfferStatus.PENDING, expires_at__gt=timezone.now()
            )
        ),
        viewer_is_holder=models.Exists(
            DriverOffer.objects.filter(
                request=models.OuterRef("pk"),
                driver_id=driver.id,
                status=OfferStatus.PENDING,
                expires_at__gt=timezone.now(),
            )
        ),
    )
    return driver, list(qs.order_by("created_at")[:1000])


# --- scheduled jobs -----------------------------------------------------------


def expire_due_requests(batch_size: int = 500) -> int:
    """Expire WAITING and ACKNOWLEDGED requests past ``expires_at`` and broadcast removal.

    Acknowledged requests carry their own (extended) ack TTL, so a driver who
    vanished after "أنا جاي" does not leave the passenger stuck forever.
    """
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
