from django.conf import settings
from django.contrib.auth import authenticate
from django.contrib.auth.models import update_last_login
from django.db import transaction
from rest_framework import serializers, status
from rest_framework.permissions import AllowAny, IsAuthenticated
from rest_framework.response import Response
from rest_framework.throttling import ScopedRateThrottle
from rest_framework.views import APIView
from rest_framework_simplejwt.exceptions import TokenError
from rest_framework_simplejwt.tokens import RefreshToken
from rest_framework_simplejwt.views import TokenRefreshView

from common.exceptions import ApiError, Errors
from common.permissions import IsDriver
from drivers.models import Driver
from drivers.serializers import DriverSelfSerializer

from .models import User


class DriverLoginSerializer(serializers.Serializer):
    email = serializers.EmailField()
    password = serializers.CharField(trim_whitespace=False, max_length=128)


class DriverRegisterSerializer(DriverLoginSerializer):
    full_name = serializers.CharField(max_length=150)
    phone = serializers.CharField(max_length=32, required=False, allow_blank=True)
    password = serializers.CharField(trim_whitespace=False, min_length=8, max_length=128)


def _token_response(user: User, http_status=status.HTTP_200_OK):
    refresh = RefreshToken.for_user(user)
    refresh["role"] = "driver"
    return Response(
        {
            "access": str(refresh.access_token),
            "refresh": str(refresh),
            "access_expires_in": int(settings.SIMPLE_JWT["ACCESS_TOKEN_LIFETIME"].total_seconds()),
            "user": {"id": str(user.id), "email": user.email, "full_name": user.full_name, "role": "driver"},
            "driver": DriverSelfSerializer(user.driver_profile).data,
        },
        status=http_status,
    )


class DriverLoginView(APIView):
    authentication_classes = []
    permission_classes = [AllowAny]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "login"

    def post(self, request):
        serializer = DriverLoginSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        user = authenticate(
            request,
            email=serializer.validated_data["email"].lower(),
            password=serializer.validated_data["password"],
        )
        if user is None or not user.is_active:
            raise ApiError(
                "invalid_credentials", "تعذر تسجيل الدخول. تحقق من البريد وكلمة المرور.", status.HTTP_401_UNAUTHORIZED
            )
        if not user.is_driver:
            raise Errors.driver_profile_missing()
        update_last_login(None, user)
        return _token_response(user)


class DriverRegisterView(APIView):
    """Disabled unless TRANSPORT.DRIVER_SELF_REGISTRATION is true (drivers see passenger locations)."""

    authentication_classes = []
    permission_classes = [AllowAny]
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "login"

    def post(self, request):
        if not settings.TRANSPORT["DRIVER_SELF_REGISTRATION"]:
            raise Errors.registration_disabled()
        serializer = DriverRegisterSerializer(data=request.data)
        serializer.is_valid(raise_exception=True)
        data = serializer.validated_data
        if User.objects.filter(email__iexact=data["email"]).exists():
            raise ApiError("email_taken", "هذا البريد مسجّل مسبقاً", status.HTTP_409_CONFLICT)
        with transaction.atomic():
            user = User.objects.create_user(
                data["email"], data["password"], full_name=data["full_name"], phone=data.get("phone", "")
            )
            Driver.objects.create(user=user)
        return _token_response(user, status.HTTP_201_CREATED)


class ThrottledTokenRefreshView(TokenRefreshView):
    throttle_classes = [ScopedRateThrottle]
    throttle_scope = "token_refresh"


class LogoutView(APIView):
    """Blacklist the refresh token so it can never mint new access tokens."""

    permission_classes = [IsAuthenticated]

    def post(self, request):
        raw = request.data.get("refresh")
        if raw:
            try:
                RefreshToken(raw).blacklist()
            except TokenError:
                pass
        return Response(status=status.HTTP_204_NO_CONTENT)


class MeView(APIView):
    permission_classes = [IsDriver]

    def get(self, request):
        user = request.user
        return Response(
            {
                "user": {"id": str(user.id), "email": user.email, "full_name": user.full_name, "role": "driver"},
                "driver": DriverSelfSerializer(user.driver_profile).data,
            }
        )
