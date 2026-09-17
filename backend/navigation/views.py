from rest_framework import serializers
from rest_framework.response import Response
from rest_framework.throttling import ScopedRateThrottle
from rest_framework.views import APIView

from common.permissions import IsGuestOrDriver

from .pickup import pickup_route


class PickupRouteQuerySerializer(serializers.Serializer):
    request_id = serializers.UUIDField()


class PickupRouteView(APIView):
    """Road route from the acknowledging driver to the passenger's waiting point.

    ``GET /api/v1/navigation/pickup-route/?request_id=<uuid>``

    Available to the acknowledging driver and to the passenger who owns the
    request. Positions come from the server, never from query parameters.
    """

    permission_classes = [IsGuestOrDriver]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "pickup_route"

    def get(self, request):
        query = PickupRouteQuerySerializer(data=request.query_params)
        query.is_valid(raise_exception=True)
        return Response(pickup_route(request, query.validated_data["request_id"]).as_dict())
