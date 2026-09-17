from rest_framework import serializers

from .geometry import map_geometry
from .models import Service
from .routing import RouteBuildError, geojson_to_linestring, geojson_to_multilinestring


class ServiceSerializer(serializers.ModelSerializer):
    class Meta:
        model = Service
        fields = (
            "id",
            "slug",
            "name_ar",
            "name_en",
            "start_name",
            "start_name_en",
            "end_name",
            "end_name_en",
            "is_active",
            "corridor_width_m",
            "corridor_validation_enabled",
            "request_ttl_min",
            "ack_ttl_min",
            "default_zoom",
            "min_zoom",
            "max_zoom",
            "route_source",
            "route_verified",
            "version",
            "updated_at",
        )


class ServiceDetailSerializer(ServiceSerializer):
    """Service + everything the map needs.

    ``route_geojson`` is the road centerline; ``service_area_geojson`` the corridor
    around it; ``bounds`` the camera focus (service area + ``map_padding_m``).
    Passenger and driver apps use exactly these values.
    """

    route_geojson = serializers.SerializerMethodField()
    service_area_geojson = serializers.SerializerMethodField()
    bounds = serializers.SerializerMethodField()
    center = serializers.SerializerMethodField()
    office = serializers.SerializerMethodField()

    class Meta(ServiceSerializer.Meta):
        fields = ServiceSerializer.Meta.fields + (
            "service_area_width_m",
            "map_padding_m",
            "route_geojson",
            "service_area_geojson",
            "bounds",
            "center",
            "office",
        )

    def _geometry(self, obj):
        cached = getattr(obj, "_map_geometry", None)
        if cached is None:
            cached = obj._map_geometry = map_geometry(obj)
        return cached

    def get_route_geojson(self, obj):
        if obj.route_geom is None:
            return None
        return {"type": "LineString", "coordinates": [[x, y] for x, y in obj.route_geom.coords]}

    def get_service_area_geojson(self, obj):
        return self._geometry(obj)["service_area_geojson"]

    def get_bounds(self, obj):
        return self._geometry(obj)["bounds"]

    def get_center(self, obj):
        return self._geometry(obj)["center"]

    def get_office(self, obj):
        """Reference anchor (e.g. dispatch office), shown identically to both apps
        as a landmark. Not part of the cached map geometry: it never affects
        bounds/service area, so it is read straight off the model."""
        if obj.office_point is None:
            return None
        return {"lat": obj.office_point.y, "lng": obj.office_point.x}


class RouteGeometryUpdateSerializer(serializers.Serializer):
    geojson = serializers.JSONField()
    source = serializers.ChoiceField(choices=[Service.RouteSource.GEOJSON, Service.RouteSource.MANUAL, Service.RouteSource.OSRM], default=Service.RouteSource.GEOJSON)
    waypoints = serializers.ListField(child=serializers.DictField(), required=False)

    def validate_geojson(self, value):
        try:
            return geojson_to_linestring(value)
        except RouteBuildError as exc:
            raise serializers.ValidationError(str(exc))


class ServiceAreaUpdateSerializer(serializers.Serializer):
    """Replace the covered-streets network (Service.service_area_geom).

    Purely a map-focus concern -- unlike the route endpoint this never touches
    route_verified / corridor_validation_enabled.
    """

    geojson = serializers.JSONField()

    def validate_geojson(self, value):
        try:
            return geojson_to_multilinestring(value)
        except RouteBuildError as exc:
            raise serializers.ValidationError(str(exc))
