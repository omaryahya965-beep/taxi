from django.db import transaction
from django.utils import timezone
from rest_framework import status
from rest_framework.permissions import AllowAny
from rest_framework.response import Response
from rest_framework.throttling import ScopedRateThrottle
from rest_framework.views import APIView

from common import latency
from common.exceptions import ApiError
from common.permissions import IsGuestPassenger

from . import lifecycle
from .models import GuestPassenger
from .serializers import CurrentRequestQuerySerializer, GuestSessionSerializer, OwnerRequestSerializer, WaitHereSerializer


class GuestSessionView(APIView):
    """Create or restore the passenger's invisible guest session.

    Body: ``{"installation_id": uuid, "guest_token": "<stored token or null>"}``.
    A valid stored token restores the same guest identity (so an active request
    survives app restarts); otherwise a new guest and token are issued.
    """

    authentication_classes = []
    permission_classes = [AllowAny]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "guest_session"

    def post(self, request):
        serializer = GuestSessionSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        data = serializer.validated_data

        guest = GuestPassenger.from_token(data.get("guest_token"))
        if guest is not None:
            if guest.is_blocked:
                raise ApiError("guest_blocked", "تم إيقاف هذه الجلسة", status.HTTP_403_FORBIDDEN)
            guest.touch()
            return Response({"guest_id": str(guest.id), "guest_token": data["guest_token"], "created": False})

        with transaction.atomic():
            guest, token = GuestPassenger.create_with_token(data["installation_id"], data.get("platform", ""))
        return Response({"guest_id": str(guest.id), "guest_token": token, "created": True}, status=status.HTTP_201_CREATED)


class CurrentRequestView(APIView):
    permission_classes = [IsGuestPassenger]

    def get(self, request):
        query = CurrentRequestQuerySerializer(data=request.query_params)
        query.is_valid(raise_exception=True)
        req = lifecycle.current_request(
            request.auth, service_id=query.validated_data["service_id"], direction=query.validated_data.get("direction")
        )
        return Response(
            {"request": OwnerRequestSerializer(req).data if req else None, "server_time": timezone.now()}
        )


class WaitHereView(APIView):
    permission_classes = [IsGuestPassenger]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "wait_here"

    @latency.traced("wait_here")
    def post(self, request):
        serializer = WaitHereSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        req, created = lifecycle.wait_here(request.auth, **serializer.validated_data)
        return Response(
            OwnerRequestSerializer(req).data, status=status.HTTP_201_CREATED if created else status.HTTP_200_OK
        )


class CancelRequestView(APIView):
    permission_classes = [IsGuestPassenger]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "passenger_cancel"

    @latency.traced("cancel")
    def post(self, request, pk):
        req = lifecycle.cancel_request(request.auth, pk)
        return Response(OwnerRequestSerializer(req).data)


class HeartbeatView(APIView):
    """Liveness pulse the app sends every ~20-30s while WAITING (see
    passengers.lifecycle.heartbeat). A 409 ``request_expired`` here means the
    grace period already elapsed server-side -- the client should stop
    heartbeating and reconcile via CurrentRequestView rather than retry."""

    permission_classes = [IsGuestPassenger]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "heartbeat"

    def post(self, request, pk):
        req = lifecycle.heartbeat(request.auth, pk)
        return Response(OwnerRequestSerializer(req).data)
