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
    previously_offered_to_me = serializers.SerializerMethodField()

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
            "previously_offered_to_me",
        )

    def get_previously_offered_to_me(self, obj):
        """True when this viewer once held (and lost, via timeout or decline)
        an offer for this still-WAITING request -- the precondition for a
        manual claim via the same "أنا جاي" action, bypassing whoever
        currently holds the automatic offer (see
        ``dispatch.service.claim_manually``). Always False once acknowledged
        (nothing left to claim) and False for the current holder (that is a
        normal accept, not a manual claim).
        """
        if obj.status != "waiting":
            return False
        viewer_driver_id = self.context.get("viewer_driver_id")
        if viewer_driver_id is None:
            return False
        if bool(getattr(obj, "viewer_is_holder", False)):
            return False
        annotated = getattr(obj, "viewer_had_offer", None)
        if annotated is not None:
            return bool(annotated)
        from dispatch.models import DriverOffer

        return DriverOffer.objects.filter(request=obj, driver_id=viewer_driver_id).exists()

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
        """Marker visibility vs. acting on it are two different questions.

        WAITING: any driver eligible to operate in this partition -- same
        service/direction, on shift, physically inside the service area --
        may see exactly where the passenger is; only the driver holding the
        active offer may act on it (enforced entirely server-side in
        dispatch/passengers.lifecycle, unaffected by what a marker shows).
        The offer holder always sees their own held passenger too, regardless
        of momentary GPS drift, so a card never blanks out from under them.

        ACKNOWLEDGED / PICKED_UP: once one driver has claimed a passenger,
        they stop being a generic waiting passenger for anyone else -- only
        the accepting driver still sees their point.

        Fails closed: a caller must explicitly pass ``viewer_driver_id`` (and,
        for a WAITING row, ``viewer_in_area`` or the ``viewer_is_holder``
        annotation) in the serializer context to see any location at all.
        This is what makes the partition-wide realtime broadcast (which
        cannot be customised per recipient) safe to send as-is -- it simply
        carries no context, so nobody's exact point rides along on it; the
        real broadcast to eligible drivers goes out as individual targeted
        events instead (see passengers.lifecycle).
        """
        viewer_driver_id = self.context.get("viewer_driver_id")
        if viewer_driver_id is None:
            return False
        if obj.status in ("acknowledged", "picked_up"):
            return str(obj.acknowledged_by_id) == str(viewer_driver_id)
        if obj.status == "waiting":
            if bool(getattr(obj, "viewer_is_holder", False)):
                return True
            return bool(self.context.get("viewer_in_area", False))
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
