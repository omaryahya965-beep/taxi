"""Driver shift domain logic. Driver identity always comes from the authenticated user."""

from datetime import timedelta

from django.conf import settings
from django.db import transaction
from django.utils import timezone

from common.choices import validate_direction
from common.exceptions import Errors
from common.geo import make_point
from realtime.groups import fleet_group, user_group
from realtime.publisher import EventType, Topic, publish_event, publish_revoke
from services.geometry import covers_point
from services.models import Service

from .models import Driver, DriverLocationEvent, DriverReport, DriverStatus
from .serializers import DriverPublicSerializer


def get_driver(user, *, for_update: bool = False) -> Driver:
    qs = Driver.objects.select_related("user")
    if for_update:
        qs = qs.select_for_update()
    driver = qs.filter(user=user).first()
    if driver is None or not user.is_active:
        raise Errors.driver_profile_missing()
    return driver


def publish_driver_updated(driver: Driver, service: Service | None = None):
    """Broadcast this driver's live position, but only while they are
    physically inside the authoritative service-area polygon.

    The REST fleet endpoint already filters by the same polygon
    (``Driver.objects.visible``); without this check a driver who wandered
    outside it would still be pushed live to every socket in the partition
    until their next snapshot fetch caught up. A driver currently outside is
    announced as removed instead, using the same event other clients already
    handle for "no longer visible".
    """
    from services.geometry import service_area_polygon

    if service is None:
        service = Service.objects.only("id", "area_polygon", "area_inputs_hash").get(pk=driver.service_id)
    polygon = service_area_polygon(service)
    if polygon is not None and driver.location is not None and not polygon.covers(driver.location):
        _publish_driver_removed(driver.id, driver.service_id, driver.direction, reason="outside_area")
        _clear_approach(driver, "driver_left_area")
        return
    publish_event(
        fleet_group(driver.service_id, driver.direction),
        topic=Topic.FLEET,
        event_type=EventType.DRIVER_UPDATED,
        service_id=driver.service_id,
        direction=driver.direction,
        data=DriverPublicSerializer(driver).data,
    )


def _publish_driver_removed(driver_id, service_id, direction, reason: str):
    publish_event(
        fleet_group(service_id, direction),
        topic=Topic.FLEET,
        event_type=EventType.DRIVER_REMOVED,
        service_id=service_id,
        direction=direction,
        data={"id": str(driver_id)},
        reason=reason,
    )


def _clear_approach(driver: Driver, reason: str):
    """Release the "أنا جاي" claim this driver holds (if any) and publish it."""
    from passengers.lifecycle import clear_approach_for_driver

    clear_approach_for_driver(driver.id, reason)


def _leave_partition(driver: Driver, reason: str):
    """Announce departure from the current partition and revoke passenger-event access."""
    _clear_approach(driver, reason)
    if driver.service_id and driver.direction and driver.status != DriverStatus.OFFLINE:
        _publish_driver_removed(driver.id, driver.service_id, driver.direction, reason)
    publish_revoke(user_group(driver.user_id), topic=Topic.PASSENGERS, reason=reason)


def update_profile(user, *, vehicle_number=None, seat_capacity=None, available_seats=None) -> Driver:
    with transaction.atomic():
        driver = get_driver(user, for_update=True)
        if vehicle_number is not None:
            driver.vehicle_number = vehicle_number.strip()
        if seat_capacity is not None:
            driver.seat_capacity = seat_capacity
        if available_seats is not None:
            driver.available_seats = min(available_seats, 20)
        if driver.is_on_shift:
            driver.status = driver.status_for_seats()
        driver.save()
        if driver.is_on_shift:
            publish_driver_updated(driver)
    return driver


def start_service(user, *, service_id, direction, latitude, longitude, available_seats=None) -> Driver:
    validate_direction(direction)
    point = make_point(latitude, longitude)
    with transaction.atomic():
        driver = get_driver(user, for_update=True)
        if not driver.vehicle_number:
            raise Errors.vehicle_required()
        service = Service.objects.active().filter(pk=service_id).first()
        if service is None:
            raise Errors.service_not_found()

        # Same gate as the passenger side (passengers/lifecycle.py::_check_
        # service_area): once a service's own polygon has been visually
        # confirmed (area_validation_enabled), a driver starting outside it
        # is refused outright rather than silently started but excluded from
        # every passenger-facing query -- see also publish_driver_updated,
        # which still handles a driver who was inside and later drifts out.
        if service.area_validation_enabled and not covers_point(service, point):
            raise Errors.outside_service_area()

        # One active shift at a time, enforced here rather than only in the app:
        # a driver already working one line must end that shift before starting
        # another, so they can never be live in two services at once. Switching
        # *direction* within the same service stays allowed (it is the same
        # shift moving to the opposite partition).
        if driver.is_on_shift and driver.service_id != service.id:
            raise Errors.shift_active_on_other_service()

        changing_partition = driver.is_on_shift and driver.direction != direction
        if changing_partition:
            _leave_partition(driver, reason="partition_changed")

        now = timezone.now()
        if not driver.is_on_shift or changing_partition:
            driver.shift_started_at = now
        driver.service = service
        driver.direction = direction
        if available_seats is not None:
            driver.available_seats = available_seats
        driver.location = point
        driver.last_seen = now
        driver.status = driver.status_for_seats()
        driver.save()
        _record_history(driver, force=True)
        publish_driver_updated(driver, service)
    return driver


def end_service(user) -> Driver:
    with transaction.atomic():
        driver = get_driver(user, for_update=True)
        if driver.is_on_shift:
            _leave_partition(driver, reason="service_ended")
        driver.status = DriverStatus.OFFLINE
        driver.last_seen = timezone.now()
        driver.shift_started_at = None
        driver.save()
    return driver


def update_location(user, *, latitude, longitude, available_seats=None, heading=None) -> Driver:
    point = make_point(latitude, longitude)
    with transaction.atomic():
        driver = get_driver(user, for_update=True)
        if not driver.is_on_shift:
            raise Errors.driver_not_active()
        driver.location = point
        driver.last_seen = timezone.now()
        if heading is not None:
            driver.heading = heading % 360
        if available_seats is not None:
            driver.available_seats = available_seats
        driver.status = driver.status_for_seats()
        driver.save(update_fields=["location", "heading", "last_seen", "available_seats", "status", "updated_at"])
        _record_history(driver)
        publish_driver_updated(driver)
    return driver


def _record_history(driver: Driver, *, force: bool = False):
    interval = timedelta(seconds=settings.TRANSPORT["DRIVER_HISTORY_INTERVAL_SECONDS"])
    if not force:
        last = driver.location_events.order_by("-recorded_at").values_list("recorded_at", flat=True).first()
        if last is not None and timezone.now() - last < interval:
            return
    DriverLocationEvent.objects.create(
        driver=driver,
        service_id=driver.service_id,
        direction=driver.direction,
        location=driver.location,
        available_seats=driver.available_seats,
        status=driver.status,
    )


def create_report(user, *, report_type, latitude=None, longitude=None) -> DriverReport:
    driver = get_driver(user)
    if driver.service_id is None:
        raise Errors.driver_not_active()
    location = make_point(latitude, longitude) if latitude is not None and longitude is not None else None
    return DriverReport.objects.create(driver=driver, service_id=driver.service_id, report_type=report_type, location=location)


def mark_stale_drivers_offline() -> int:
    """Switch off drivers that stopped reporting (app killed, no network)."""
    cutoff = timezone.now() - timedelta(minutes=settings.TRANSPORT["DRIVER_STALE_OFFLINE_MINUTES"])
    count = 0
    stale_ids = list(Driver.objects.on_shift().filter(last_seen__lt=cutoff).values_list("id", flat=True)[:500])
    for driver_id in stale_ids:
        with transaction.atomic():
            driver = Driver.objects.select_for_update(skip_locked=True).filter(pk=driver_id, last_seen__lt=cutoff).first()
            if driver is None or not driver.is_on_shift:
                continue
            _leave_partition(driver, reason="stale")
            driver.status = DriverStatus.OFFLINE
            driver.shift_started_at = None
            driver.save(update_fields=["status", "shift_started_at", "updated_at"])
            count += 1
    return count
