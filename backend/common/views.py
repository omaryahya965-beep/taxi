import hmac
import os

from django.db import connection
from django.utils import timezone
from rest_framework.decorators import api_view, authentication_classes, permission_classes, throttle_classes
from rest_framework.permissions import AllowAny
from rest_framework.response import Response

from drivers.shift import mark_stale_drivers_offline
from passengers.lifecycle import expire_due_requests
from passengers.retention import run_retention_cleanup


@api_view(["GET"])
@authentication_classes([])
@permission_classes([AllowAny])
def health(request):
    with connection.cursor() as cursor:
        cursor.execute("SELECT postgis_lib_version()")
        postgis = cursor.fetchone()[0]
    return Response({"status": "ok", "postgis": postgis, "server_time": timezone.now()})


@api_view(["GET"])
@authentication_classes([])
@permission_classes([AllowAny])
@throttle_classes([])
def cron_maintenance(request):
    """One pass of the scheduler jobs, called by Vercel Cron (which cannot host
    the long-running ``run_scheduler`` loop). Closed unless ``CRON_SECRET`` is set
    and sent as ``Authorization: Bearer <secret>``."""
    secret = os.environ.get("CRON_SECRET", "")
    supplied = request.headers.get("Authorization", "")
    if not secret or not hmac.compare_digest(supplied, f"Bearer {secret}"):
        return Response(status=404)
    return Response(
        {
            "expired_requests": expire_due_requests(),
            "stale_drivers_offline": mark_stale_drivers_offline(),
            "retention": run_retention_cleanup(),
        }
    )
