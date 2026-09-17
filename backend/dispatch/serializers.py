from rest_framework import serializers

from .models import DriverOffer


class DriverOfferSerializer(serializers.ModelSerializer):
    request_id = serializers.UUIDField(read_only=True)
    eta_seconds = serializers.SerializerMethodField()
    distance_m = serializers.SerializerMethodField()

    class Meta:
        model = DriverOffer
        fields = (
            "id",
            "request_id",
            "rank",
            "eta_seconds",
            "distance_m",
            "ranking_source",
            "status",
            "offered_at",
            "expires_at",
        )

    def get_eta_seconds(self, obj):
        return round(obj.eta_seconds) if obj.eta_seconds is not None else None

    def get_distance_m(self, obj):
        return round(obj.distance_m) if obj.distance_m is not None else None
