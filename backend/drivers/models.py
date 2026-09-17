import uuid
from datetime import timedelta

from django.conf import settings
from django.contrib.gis.db import models
from django.core.validators import MaxValueValidator, MinValueValidator
from django.utils import timezone

from common.choices import Direction


class DriverStatus(models.TextChoices):
    OFFLINE = "offline", "غير متصل"
    ONLINE = "online", "على الخط"
    BUSY = "busy", "ممتلئ"


class DriverQuerySet(models.QuerySet):
    def on_shift(self):
        return self.exclude(status=DriverStatus.OFFLINE).filter(service__isnull=False, direction__isnull=False)

    def visible(self, service_id, direction=None, *, area_polygon=None):
        """Drivers passengers should see: on shift, on this route, reported recently.

        ``area_polygon`` (the service area) filters in PostGIS rather than in
        the app, so a driver who has left the covered streets is never sent to
        a client at all.
        """
        cutoff = timezone.now() - timedelta(seconds=settings.TRANSPORT["DRIVER_ACTIVE_SECONDS"])
        qs = self.on_shift().filter(service_id=service_id, last_seen__gte=cutoff, location__isnull=False)
        if direction:
            qs = qs.filter(direction=direction)
        if area_polygon is not None:
            qs = qs.filter(location__coveredby=area_polygon)
        return qs


class Driver(models.Model):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    user = models.OneToOneField(settings.AUTH_USER_MODEL, on_delete=models.CASCADE, related_name="driver_profile")
    vehicle_number = models.CharField("رقم السيارة", max_length=32, blank=True)
    seat_capacity = models.PositiveSmallIntegerField(
        "عدد المقاعد", default=7, validators=[MinValueValidator(1), MaxValueValidator(20)]
    )
    available_seats = models.PositiveSmallIntegerField(
        "المقاعد المتاحة", default=7, validators=[MaxValueValidator(20)]
    )

    # Indexed through driver_partition_idx (service is its leading column).
    service = models.ForeignKey(
        "services.Service", on_delete=models.PROTECT, null=True, blank=True, related_name="drivers", db_index=False
    )
    direction = models.CharField("الاتجاه", max_length=8, choices=Direction.choices, null=True, blank=True)
    status = models.CharField("الحالة", max_length=8, choices=DriverStatus.choices, default=DriverStatus.OFFLINE)
    location = models.PointField("الموقع", srid=4326, null=True, blank=True)
    # Direction of travel in degrees clockwise from north (for rotating the marker).
    heading = models.FloatField("اتجاه الحركة", null=True, blank=True)
    last_seen = models.DateTimeField("آخر ظهور", null=True, blank=True)
    shift_started_at = models.DateTimeField(null=True, blank=True)
    # Fairness tie-breaker only: among drivers with near-identical road ETA the
    # one idle longest is offered first (see dispatch/candidates.py).
    last_assigned_at = models.DateTimeField("آخر إسناد راكب", null=True, blank=True)

    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    objects = DriverQuerySet.as_manager()

    class Meta:
        verbose_name = "سائق"
        verbose_name_plural = "السائقون"
        indexes = [
            models.Index(fields=["service", "direction", "status", "last_seen"], name="driver_partition_idx"),
        ]
        constraints = [
            models.CheckConstraint(condition=models.Q(available_seats__lte=20), name="driver_seats_max_20"),
            models.CheckConstraint(
                condition=models.Q(direction__isnull=True) | models.Q(direction__in=Direction.values),
                name="driver_direction_valid",
            ),
            models.CheckConstraint(condition=models.Q(status__in=DriverStatus.values), name="driver_status_valid"),
            # An on-shift driver always belongs to exactly one route partition.
            models.CheckConstraint(
                condition=models.Q(status=DriverStatus.OFFLINE)
                | (models.Q(service__isnull=False) & models.Q(direction__isnull=False)),
                name="driver_on_shift_has_partition",
            ),
        ]

    def __str__(self):
        return f"{self.vehicle_number or '-'} ({self.user})"

    @property
    def is_on_shift(self) -> bool:
        return self.status != DriverStatus.OFFLINE and self.service_id is not None and self.direction is not None

    def status_for_seats(self) -> str:
        return DriverStatus.BUSY if self.available_seats <= 0 else DriverStatus.ONLINE


class DriverLocationEvent(models.Model):
    """Sparse location history (server-throttled), pruned by retention policy."""

    # Indexed through driver_loc_event_recent_idx (driver is its leading column).
    driver = models.ForeignKey(Driver, on_delete=models.CASCADE, related_name="location_events", db_index=False)
    service = models.ForeignKey("services.Service", on_delete=models.SET_NULL, null=True)
    direction = models.CharField(max_length=8, choices=Direction.choices, null=True)
    location = models.PointField(srid=4326)
    available_seats = models.PositiveSmallIntegerField()
    status = models.CharField(max_length=8, choices=DriverStatus.choices)
    recorded_at = models.DateTimeField(default=timezone.now, db_index=True)

    class Meta:
        verbose_name = "سجل موقع سائق"
        verbose_name_plural = "سجل مواقع السائقين"
        indexes = [models.Index(fields=["driver", "-recorded_at"], name="driver_loc_event_recent_idx")]


class DriverReport(models.Model):
    class ReportType(models.TextChoices):
        FOUND_PASSENGERS = "found_passengers", "وجدت الركاب"
        DID_NOT_FIND_PASSENGERS = "did_not_find_passengers", "لم أجد ركاباً"
        SERVICE_FULL = "service_full", "السيرفس ممتلئ"
        SERVICE_ENDED = "service_ended", "انتهى السيرفس"

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    driver = models.ForeignKey(Driver, on_delete=models.CASCADE, related_name="reports")
    service = models.ForeignKey("services.Service", on_delete=models.PROTECT)
    report_type = models.CharField(max_length=32, choices=ReportType.choices)
    location = models.PointField(srid=4326, null=True, blank=True)
    created_at = models.DateTimeField(auto_now_add=True, db_index=True)

    class Meta:
        verbose_name = "بلاغ سائق"
        verbose_name_plural = "بلاغات السائقين"
