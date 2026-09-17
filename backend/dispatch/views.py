from rest_framework.response import Response
from rest_framework.throttling import ScopedRateThrottle
from rest_framework.views import APIView

from common.permissions import IsDriver
from drivers.shift import get_driver
from passengers.serializers import DriverViewRequestSerializer

from . import service
from .models import DriverOffer, OfferStatus
from .serializers import DriverOfferSerializer


class MyOfferView(APIView):
    """The offer this driver currently holds, if any.

    The authoritative snapshot behind the realtime ``passenger_offer`` event:
    a driver that reconnects mid-offer restores the card from here.
    """

    permission_classes = [IsDriver]

    def get(self, request):
        driver = get_driver(request.user)
        offer = (
            DriverOffer.objects.pending()
            .select_related("request")
            .filter(driver=driver)
            .order_by("-offered_at")
            .first()
        )
        if offer is None:
            return Response({"offer": None, "request": None})
        return Response(
            {
                "offer": DriverOfferSerializer(offer).data,
                "request": DriverViewRequestSerializer(offer.request, context={"viewer_driver_id": driver.id}).data,
            }
        )


class DeclineOfferView(APIView):
    """"تخطي": release this offer so the next-best driver is tried immediately."""

    permission_classes = [IsDriver]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "acknowledge"

    def post(self, request, pk):
        driver = get_driver(request.user)
        service.decline(driver, pk)
        # Idempotent: an offer that already expired or was taken is not an error.
        return Response({"status": OfferStatus.DECLINED, "request_id": str(pk)})
