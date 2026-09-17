from django.db import transaction
from django.shortcuts import get_object_or_404
from rest_framework import generics
from rest_framework.permissions import AllowAny, IsAdminUser
from rest_framework.response import Response
from rest_framework.views import APIView

from .models import Service
from .serializers import (
    RouteGeometryUpdateSerializer,
    ServiceAreaUpdateSerializer,
    ServiceDetailSerializer,
    ServiceSerializer,
)


class ServiceListView(generics.ListAPIView):
    """Public: the service catalogue is needed before any session exists."""

    authentication_classes = []
    permission_classes = [AllowAny]
    serializer_class = ServiceSerializer
    pagination_class = None
    queryset = Service.objects.active()

    def list(self, request, *args, **kwargs):
        return Response({"results": self.get_serializer(self.get_queryset(), many=True).data})


class ServiceDetailView(generics.RetrieveAPIView):
    authentication_classes = []
    permission_classes = [AllowAny]
    serializer_class = ServiceDetailSerializer
    queryset = Service.objects.active()


class ServiceRouteUpdateView(APIView):
    """Staff-only: replace a route's geometry without shipping a Flutter update.

    The new geometry is stored unverified and corridor validation is switched
    off until someone confirms it on the map (admin action / verify_route).
    """

    permission_classes = [IsAdminUser]

    def put(self, request, pk):
        serializer = RouteGeometryUpdateSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        with transaction.atomic():
            service = get_object_or_404(Service.objects.select_for_update(), pk=pk)
            service.set_route(
                serializer.validated_data["geojson"],
                serializer.validated_data["source"],
                waypoints=serializer.validated_data.get("waypoints"),
            )
            service.full_clean()
            service.save()
        return Response(ServiceDetailSerializer(service).data)


class ServiceAreaUpdateView(APIView):
    """Staff-only: replace the covered-streets network (Service.service_area_geom).

    Distinct from the route endpoint above: this only widens/refines the map
    focus (service area + camera bounds) and never touches route_verified or
    corridor_validation_enabled.
    """

    permission_classes = [IsAdminUser]

    def put(self, request, pk):
        serializer = ServiceAreaUpdateSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        with transaction.atomic():
            service = get_object_or_404(Service.objects.select_for_update(), pk=pk)
            service.set_service_area(serializer.validated_data["geojson"])
            service.full_clean()
            service.save()
        return Response(ServiceDetailSerializer(service).data)
