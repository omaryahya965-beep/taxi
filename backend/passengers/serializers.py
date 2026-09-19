from rest_framework import serializers

from common.choices import Direction
from drivers.serializers import point_lat, point_lng

from .models import PassengerRequest


class DriverViewRequestSerializer(serializers.ModelSerializer):
    """A waiting passenger as drivers see it: pickup point and state, no passenger identity."""

    service_id = serializers.UUIDField(read_only=True)
    approaching_driver_id = serializers.UUIDField(read_only=True, allow_null=True)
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
            "approaching_driver_id",
            "approaching_at",
            "expires_at",
            "created_at",
            "updated_at",
        )

    def _location_visible(self, obj) -> bool:
        """Marker visibility is server-derived, never client-decided.

        WAITING: any driver eligible to operate in this partition -- same
        service/direction, on shift, physically inside the service area --
        may see exactly where the passenger is. There is no further
        assignment/ownership concept in the presence-only product: every
        matching driver sees every active passenger equally.

        Fails closed: a caller must explicitly pass ``viewer_driver_id`` (and,
        for a WAITING row, ``viewer_in_area``) in the serializer context to
        see any location at all. This is what makes the partition-wide
        realtime broadcast (which cannot be customised per recipient) safe to
        send as-is -- it simply carries no context, so nobody's exact point
        rides along on it; the real broadcast to eligible drivers goes out as
        individual targeted events instead (see passengers.lifecycle).
        """
        viewer_driver_id = self.context.get("viewer_driver_id")
        if viewer_driver_id is None:
            return False
        if obj.status == "waiting":
            return bool(self.context.get("viewer_in_area", False))
        return False

    def get_latitude(self, obj):
        return point_lat(obj.location) if self._location_visible(obj) else None

    def get_longitude(self, obj):
        return point_lng(obj.location) if self._location_visible(obj) else None


class OwnerRequestSerializer(DriverViewRequestSerializer):
    """The passenger's own request, including their own exact location.

    Always shows the exact location: it is the passenger's own submitted
    point, so the driver-only visibility gate above does not apply here.
    """

    passenger_id = serializers.UUIDField(read_only=True)

    class Meta(DriverViewRequestSerializer.Meta):
        fields = DriverViewRequestSerializer.Meta.fields + ("passenger_id",)

    def get_latitude(self, obj):
        return point_lat(obj.location)

    def get_longitude(self, obj):
        return point_lng(obj.location)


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
