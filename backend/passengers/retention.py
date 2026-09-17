"""Retention policy: keep precise locations only as long as they are operationally useful."""

from datetime import timedelta

from django.conf import settings
from django.db.models import Exists, OuterRef
from django.utils import timezone

from drivers.models import DriverLocationEvent, DriverReport

from .models import ACTIVE_STATUSES, TERMINAL_STATUSES, GuestPassenger, PassengerRequest


def run_retention_cleanup(now=None) -> dict:
    now = now or timezone.now()
    cfg = settings.TRANSPORT

    requests_deleted, _ = PassengerRequest.objects.filter(
        status__in=TERMINAL_STATUSES,
        updated_at__lt=now - timedelta(hours=cfg["PASSENGER_REQUEST_RETENTION_HOURS"]),
    ).delete()

    locations_deleted, _ = DriverLocationEvent.objects.filter(
        recorded_at__lt=now - timedelta(days=cfg["DRIVER_LOCATION_RETENTION_DAYS"])
    ).delete()

    reports_deleted, _ = DriverReport.objects.filter(
        created_at__lt=now - timedelta(days=cfg.get("DRIVER_REPORT_RETENTION_DAYS", 90))
    ).delete()

    has_active = PassengerRequest.objects.filter(passenger=OuterRef("pk"), status__in=ACTIVE_STATUSES)
    guests_deleted, _ = (
        GuestPassenger.objects.annotate(has_active=Exists(has_active))
        .filter(has_active=False, last_seen_at__lt=now - timedelta(days=cfg["GUEST_SESSION_RETENTION_DAYS"]))
        .delete()
    )

    return {
        "passenger_requests": requests_deleted,
        "driver_location_events": locations_deleted,
        "driver_reports": reports_deleted,
        "guest_sessions": guests_deleted,
    }
