from rest_framework.permissions import BasePermission


def is_guest(request) -> bool:
    return bool(getattr(request.user, "is_guest", False)) and request.auth is not None


def is_driver(request) -> bool:
    user = request.user
    return (
        bool(user and user.is_authenticated)
        and not getattr(user, "is_guest", False)
        and user.is_active
        and getattr(user, "is_driver", False)
    )


class IsGuestPassenger(BasePermission):
    message = "هذه العملية متاحة للركاب فقط"

    def has_permission(self, request, view):
        return is_guest(request)


class IsDriver(BasePermission):
    message = "هذه العملية متاحة للسائقين فقط"

    def has_permission(self, request, view):
        return is_driver(request)


class IsGuestOrDriver(BasePermission):
    def has_permission(self, request, view):
        return is_guest(request) or is_driver(request)
