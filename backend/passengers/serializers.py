from django.utils import timezone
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
    has_pending_offer = serializers.SerializerMethodField()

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
            "has_pending_offer",
        )

    def get_has_pending_offer(self, obj):
        """Whether *some* driver currently holds a live offer for this request.

        Never says which driver -- that stays private -- but lets a driver who
        does not hold the offer tell "someone else has this right now" apart
        from "nobody has this yet", instead of the UI assuming the latter
        always means the former.

        ``driver_snapshot`` annotates this via one `Exists` subquery for the
        whole list; single-object serialization (a realtime push, an
        acknowledge/decline response) falls back to one direct query here.
        """
        annotated = getattr(obj, "has_pending_offer", None)
        if annotated is not None:
            return bool(annotated)
        from dispatch.models import DriverOffer, OfferStatus

        return DriverOffer.objects.filter(
            request=obj, status=OfferStatus.PENDING, expires_at__gt=timezone.now()
        ).exists()

    def _location_visible(self, obj) -> bool:
        """Only the driver currently holding this passenger's active offer
        (or, once acknowledged, the driver who accepted them) may see their
        exact point. Every other driver in the partition sees the request
        exists (id, status, has_pending_offer) but never where it is.

        Fails closed: a caller must explicitly pass ``viewer_driver_id`` in
        the serializer context to see any location at all. This is what makes
        the partition-wide realtime broadcast (which cannot be customised per
        recipient) safe to send as-is -- it simply carries no context, so
        nobody's exact point rides along on it.
        """
        viewer_driver_id = self.context.get("viewer_driver_id")
        if viewer_driver_id is None:
            return False
        if obj.status in ("acknowledged", "picked_up"):
            # The picking-up driver already has this passenger in the car; no
            # new information is disclosed by echoing it back in their own
            # action response (the partition-wide removal event that follows
            # a pickup carries no location field at all, for everyone else).
            return str(obj.acknowledged_by_id) == str(viewer_driver_id)
        if obj.status == "waiting":
            annotated = getattr(obj, "viewer_is_holder", None)
            if annotated is not None:
                return bool(annotated)
            from dispatch.models import DriverOffer, OfferStatus

            return DriverOffer.objects.filter(
                request=obj, driver_id=viewer_driver_id, status=OfferStatus.PENDING, expires_at__gt=timezone.now()
            ).exists()
        return False

    def get_latitude(self, obj):
        return point_lat(obj.location) if self._location_visible(obj) else None

    def get_longitude(self, obj):
        return point_lng(obj.location) if self._location_visible(obj) else None


class OwnerRequestSerializer(DriverViewRequestSerializer):
    """The passenger's own request, including who is coming.

    Always shows the exact location: it is the passenger's own submitted
    point, so the driver-only visibility gate above does not apply here.
    """

    passenger_id = serializers.UUIDField(read_only=True)
    acknowledged_driver = serializers.SerializerMethodField()

    class Meta(DriverViewRequestSerializer.Meta):
        fields = DriverViewRequestSerializer.Meta.fields + ("passenger_id", "acknowledged_driver")

    def get_latitude(self, obj):
        return point_lat(obj.location)

    def get_longitude(self, obj):
        return point_lng(obj.location)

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
