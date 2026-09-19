"""Consistent JSON error envelope.

Every error response has the shape::

    {"error": {"code": "<stable_machine_code>", "message": "<Arabic user text>", "details": {...}}}

Clients branch on ``code``; ``message`` is safe to show to users as-is.
"""

import logging

from django.core.exceptions import PermissionDenied as DjangoPermissionDenied
from django.http import Http404
from rest_framework import exceptions, status
from rest_framework.response import Response
from rest_framework.views import exception_handler

logger = logging.getLogger(__name__)


class ApiError(exceptions.APIException):
    """Domain error with a stable code and an Arabic message."""

    def __init__(self, code: str, message: str, http_status: int = status.HTTP_400_BAD_REQUEST, details=None):
        super().__init__(detail=message, code=code)
        self.status_code = http_status
        self.error_code = code
        self.message = message
        self.details = details or {}


# Catalogue of domain errors. Keep codes stable: Flutter maps on them.
class Errors:
    @staticmethod
    def invalid_coordinates():
        return ApiError("invalid_coordinates", "الموقع غير صالح")

    @staticmethod
    def invalid_direction():
        return ApiError("invalid_direction", "اتجاه غير صالح")

    @staticmethod
    def service_not_found():
        return ApiError("service_not_found", "المسار غير متاح", status.HTTP_404_NOT_FOUND)

    @staticmethod
    def outside_corridor(distance_m: float, corridor_m: int):
        return ApiError(
            "outside_corridor",
            "أنت خارج منطقة الخدمة لهذا المسار. اقترب من خط السيرفس ثم حاول مرة أخرى.",
            status.HTTP_422_UNPROCESSABLE_ENTITY,
            {"distance_m": round(distance_m), "corridor_width_m": corridor_m},
        )

    @staticmethod
    def outside_service_area():
        return ApiError(
            "outside_service_area",
            "أنت خارج منطقة خدمة هذا الخط",
            status.HTTP_422_UNPROCESSABLE_ENTITY,
        )

    @staticmethod
    def request_not_found():
        return ApiError("request_not_found", "الطلب غير موجود أو انتهى", status.HTTP_404_NOT_FOUND)

    @staticmethod
    def request_expired():
        return ApiError("request_expired", "انتهت صلاحية طلب الانتظار", status.HTTP_409_CONFLICT)

    @staticmethod
    def invalid_transition(current_status: str):
        return ApiError(
            "invalid_transition",
            "لا يمكن تنفيذ هذه العملية على الطلب في حالته الحالية",
            status.HTTP_409_CONFLICT,
            {"status": current_status},
        )

    @staticmethod
    def driver_not_active():
        return ApiError("driver_not_active", "ابدأ السيرفس أولاً", status.HTTP_409_CONFLICT)

    @staticmethod
    def shift_active_on_other_service():
        return ApiError(
            "shift_active_on_other_service",
            "أنهِ السيرفس الحالي قبل الانتقال إلى خط آخر",
            status.HTTP_409_CONFLICT,
        )

    @staticmethod
    def request_already_approached():
        return ApiError("request_already_approached", "هناك سائق آخر متجه لهذا الراكب", status.HTTP_409_CONFLICT)

    @staticmethod
    def driver_already_approaching():
        return ApiError(
            "driver_already_approaching", "أنت متجه لراكب آخر. ألغِ التوجه أولاً", status.HTTP_409_CONFLICT
        )

    @staticmethod
    def not_approaching_driver():
        return ApiError("not_approaching_driver", "هذا التوجه ليس لك", status.HTTP_403_FORBIDDEN)

    @staticmethod
    def driver_location_stale():
        return ApiError("driver_location_stale", "موقعك غير محدّث. تأكد من تشغيل الموقع ثم حاول ثانية", status.HTTP_409_CONFLICT)

    @staticmethod
    def driver_profile_missing():
        return ApiError("not_a_driver", "هذا الحساب ليس حساب سائق", status.HTTP_403_FORBIDDEN)

    @staticmethod
    def vehicle_required():
        return ApiError("vehicle_required", "أدخل رقم السيارة أو السيرفس")

    @staticmethod
    def registration_disabled():
        return ApiError(
            "registration_disabled",
            "إنشاء حسابات السائقين يتم عن طريق الإدارة. تواصل مع إدارة السيرفس.",
            status.HTTP_403_FORBIDDEN,
        )


_DRF_CODE_MAP = {
    exceptions.NotAuthenticated: ("not_authenticated", "يرجى تسجيل الدخول"),
    exceptions.AuthenticationFailed: ("authentication_failed", "انتهت الجلسة، يرجى تسجيل الدخول مرة أخرى"),
    exceptions.PermissionDenied: ("permission_denied", "غير مصرح لك بتنفيذ هذه العملية"),
    exceptions.NotFound: ("not_found", "غير موجود"),
    exceptions.MethodNotAllowed: ("method_not_allowed", "طريقة الطلب غير مسموحة"),
    exceptions.ParseError: ("parse_error", "صيغة الطلب غير صحيحة"),
    exceptions.UnsupportedMediaType: ("unsupported_media_type", "نوع المحتوى غير مدعوم"),
}


def _envelope(code, message, http_status, details=None, headers=None):
    body = {"error": {"code": code, "message": message, "details": details or {}}}
    return Response(body, status=http_status, headers=headers)


def api_exception_handler(exc, context):
    if isinstance(exc, Http404):
        exc = exceptions.NotFound()
    elif isinstance(exc, DjangoPermissionDenied):
        exc = exceptions.PermissionDenied()

    if isinstance(exc, ApiError):
        return _envelope(exc.error_code, exc.message, exc.status_code, exc.details)

    response = exception_handler(exc, context)
    if response is None:
        logger.exception("Unhandled API error", exc_info=exc)
        return _envelope("server_error", "حدث خطأ غير متوقع. حاول مرة أخرى.", status.HTTP_500_INTERNAL_SERVER_ERROR)

    headers = {k: v for k, v in response.headers.items() if k in ("Retry-After", "WWW-Authenticate")}

    if isinstance(exc, exceptions.Throttled):
        return _envelope(
            "rate_limited",
            "انتظر لحظات قبل المحاولة مرة أخرى.",
            status.HTTP_429_TOO_MANY_REQUESTS,
            {"retry_after_seconds": exc.wait},
            headers,
        )

    if isinstance(exc, exceptions.ValidationError):
        return _envelope("validation_error", "البيانات المرسلة غير صالحة", response.status_code, response.data, headers)

    # simplejwt's InvalidToken carries code "token_not_valid"; keep it stable for clients.
    detail = getattr(exc, "detail", None)
    detail_code = detail.get("code") if isinstance(detail, dict) else getattr(detail, "code", None)
    for exc_type, (code, message) in _DRF_CODE_MAP.items():
        if isinstance(exc, exc_type):
            if detail_code == "token_not_valid":
                code = "token_not_valid"
            return _envelope(code, message, response.status_code, None, headers)

    return _envelope("error", str(detail) if detail else "حدث خطأ", response.status_code, None, headers)
