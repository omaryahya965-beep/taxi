from rest_framework import serializers

from common.choices import Direction

from .models import Driver, DriverReport


def point_lat(point):
    return point.y if point is not None else None


def point_lng(point):
    return point.x if point is not None else None


class DriverPublicSerializer(serializers.ModelSerializer):
    """What passengers (and fleet events) may see about a driver."""

    service_id = serializers.UUIDField(read_only=True, allow_null=True)
    latitude = serializers.SerializerMethodField()
    longitude = serializers.SerializerMethodField()

    class Meta:
        model = Driver
        fields = (
            "id",
            "service_id",
            "direction",
            "vehicle_number",
            "status",
            "available_seats",
            "latitude",
            "longitude",
            "heading",
            "last_seen",
            "updated_at",
        )

    def get_latitude(self, obj):
        return point_lat(obj.location)

    def get_longitude(self, obj):
        return point_lng(obj.location)


class DriverSelfSerializer(DriverPublicSerializer):
    user_id = serializers.UUIDField(read_only=True)
    email = serializers.EmailField(source="user.email", read_only=True)
    full_name = serializers.CharField(source="user.full_name", read_only=True)

    class Meta(DriverPublicSerializer.Meta):
        fields = DriverPublicSerializer.Meta.fields + (
            "user_id",
            "email",
            "full_name",
            "seat_capacity",
            "shift_started_at",
            "created_at",
        )


class DriverProfileUpdateSerializer(serializers.Serializer):
    vehicle_number = serializers.CharField(max_length=32, required=False, allow_blank=False, trim_whitespace=True)
    seat_capacity = serializers.IntegerField(min_value=1, max_value=20, required=False)
    available_seats = serializers.IntegerField(min_value=0, max_value=20, required=False)


class CoordinatesSerializer(serializers.Serializer):
    # FloatField keeps full precision; range checks happen in common.geo.make_point.
    latitude = serializers.FloatField()
    longitude = serializers.FloatField()


class StartServiceSerializer(CoordinatesSerializer):
    service_id = serializers.UUIDField()
    direction = serializers.ChoiceField(choices=Direction.choices)
    available_seats = serializers.IntegerField(min_value=0, max_value=20, required=False)


class LocationUpdateSerializer(CoordinatesSerializer):
    available_seats = serializers.IntegerField(min_value=0, max_value=20, required=False)
    heading = serializers.FloatField(min_value=0, max_value=360, required=False, allow_null=True)


class DriverReportSerializer(serializers.Serializer):
    report_type = serializers.ChoiceField(choices=DriverReport.ReportType.choices)
    latitude = serializers.FloatField(required=False, allow_null=True)
    longitude = serializers.FloatField(required=False, allow_null=True)
