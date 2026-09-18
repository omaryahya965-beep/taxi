from django.utils import timezone
from rest_framework import status
from rest_framework.response import Response
from rest_framework.throttling import ScopedRateThrottle
from rest_framework.views import APIView

from common.choices import validate_direction
from common.exceptions import Errors
from common.geo import parse_bbox
from common.permissions import IsDriver, IsGuestOrDriver
from passengers import lifecycle
from passengers.serializers import DriverViewRequestSerializer
from services.geometry import service_area_polygon
from services.models import Service

from . import shift
from .models import Driver
from .serializers import (
    DriverProfileUpdateSerializer,
    DriverPublicSerializer,
    DriverReportSerializer,
    DriverSelfSerializer,
    LocationUpdateSerializer,
    StartServiceSerializer,
)


class DriverMeView(APIView):
    permission_classes = [IsDriver]

    def get(self, request):
        return Response(DriverSelfSerializer(shift.get_driver(request.user)).data)

    def patch(self, request):
        serializer = DriverProfileUpdateSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        driver = shift.update_profile(request.user, **serializer.validated_data)
        return Response(DriverSelfSerializer(driver).data)


class StartServiceView(APIView):
    permission_classes = [IsDriver]

    def post(self, request):
        serializer = StartServiceSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        driver = shift.start_service(request.user, **serializer.validated_data)
        return Response(DriverSelfSerializer(driver).data)


class EndServiceView(APIView):
    permission_classes = [IsDriver]

    def post(self, request):
        return Response(DriverSelfSerializer(shift.end_service(request.user)).data)


class DriverLocationView(APIView):
    permission_classes = [IsDriver]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "driver_location"

    def post(self, request):
        serializer = LocationUpdateSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        driver = shift.update_location(request.user, **serializer.validated_data)
        return Response(DriverSelfSerializer(driver).data)


class DriverPassengersView(APIView):
    """Authoritative snapshot of active requests in the driver's own partition.

    Optional ``?bbox=sw_lng,sw_lat,ne_lng,ne_lat`` restricts to the map viewport (PostGIS GiST).
    """

    permission_classes = [IsDriver]

    def get(self, request):
        bbox = parse_bbox(request.query_params.get("bbox"))
        driver, requests = lifecycle.driver_snapshot(request.user, bbox=bbox)
        partition = (
            {"service_id": str(driver.service_id), "direction": driver.direction} if driver.is_on_shift else None
        )
        context = {"viewer_driver_id": driver.id, "viewer_in_area": getattr(driver, "viewer_in_area", False)}
        return Response(
            {
                "results": DriverViewRequestSerializer(requests, many=True, context=context).data,
                "partition": partition,
                "server_time": timezone.now(),
            }
        )


class AcknowledgeView(APIView):
    permission_classes = [IsDriver]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "acknowledge"

    def post(self, request, pk):
        req = lifecycle.acknowledge_request(request.user, pk)
        context = {"viewer_driver_id": req.acknowledged_by_id}
        return Response(DriverViewRequestSerializer(req, context=context).data)


class PickupView(APIView):
    permission_classes = [IsDriver]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "pickup"

    def post(self, request, pk):
        req = lifecycle.pickup_request(request.user, pk)
        context = {"viewer_driver_id": req.acknowledged_by_id}
        return Response(DriverViewRequestSerializer(req, context=context).data)


class DriverReportView(APIView):
    permission_classes = [IsDriver]

    def post(self, request):
        serializer = DriverReportSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        report = shift.create_report(request.user, **serializer.validated_data)
        return Response({"id": str(report.id), "report_type": report.report_type}, status=status.HTTP_201_CREATED)


class ServiceActiveDriversView(APIView):
    """Drivers visible on a route (optionally one direction), for passenger maps."""

    permission_classes = [IsGuestOrDriver]

    def get(self, request, pk):
        service = Service.objects.active().filter(pk=pk).first()
        if service is None:
            raise Errors.service_not_found()
        direction = request.query_params.get("direction")
        if direction:
            validate_direction(direction)
        drivers = (
            Driver.objects.visible(pk, direction, area_polygon=service_area_polygon(service))
            .order_by("-last_seen")[:200]
        )
        return Response({"results": DriverPublicSerializer(drivers, many=True).data, "server_time": timezone.now()})
