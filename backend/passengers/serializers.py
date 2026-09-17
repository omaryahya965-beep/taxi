from rest_framework import serializers

from common.choices import Direction
from drivers.serializers import point_lat, point_lng

from .models import PassengerRequest


class DriverViewRequestSerializer(serializers.ModelSerializer):
    """A waiting passenger as drivers see it: pickup point and state, no passenger identity."""

    service_id = serializers.UUIDField(read_only=True)
    acknowledged_by = serializers.UUIDField(source="acknowledged_by_id", read_only=True, allow_null=True)
    latitude = serializers.SerializerMethodField()
    longitude = serializers.SerializerMethodField()

    class Meta:
        model = PassengerRequest
        fields = (
            "id",
            "service_id",
            "direction",
            "latitude",
            "longitude",
            "status",
            "expires_at",
            "acknowledged_by",
            "acknowledged_at",
            "picked_up_at",
            "cancelled_at",
            "created_at",
            "updated_at",
        )

    def get_latitude(self, obj):
        return point_lat(obj.location)

    def get_longitude(self, obj):
        return point_lng(obj.location)


class OwnerRequestSerializer(DriverViewRequestSerializer):
    """The passenger's own request, including who is coming."""

    passenger_id = serializers.UUIDField(read_only=True)
    acknowledged_driver = serializers.SerializerMethodField()

    class Meta(DriverViewRequestSerializer.Meta):
        fields = DriverViewRequestSerializer.Meta.fields + ("passenger_id", "acknowledged_driver")

    def get_acknowledged_driver(self, obj):
        driver = obj.acknowledged_by
        if driver is None:
            return None
        return {
            "id": str(driver.id),
            "vehicle_number": driver.vehicle_number,
            "latitude": point_lat(driver.location),
            "longitude": point_lng(driver.location),
            "last_seen": driver.last_seen.isoformat() if driver.last_seen else None,
        }


class GuestSessionSerializer(serializers.Serializer):
    installation_id = serializers.UUIDField()
    guest_token = serializers.CharField(required=False, allow_blank=True, allow_null=True, max_length=200)
    platform = serializers.CharField(required=False, allow_blank=True, max_length=16)


class WaitHereSerializer(serializers.Serializer):
    service_id = serializers.UUIDField()
    direction = serializers.ChoiceField(choices=Direction.choices)
    latitude = serializers.FloatField()
    longitude = serializers.FloatField()


class CurrentRequestQuerySerializer(serializers.Serializer):
    service_id = serializers.UUIDField()
    direction = serializers.ChoiceField(choices=Direction.choices, required=False)
