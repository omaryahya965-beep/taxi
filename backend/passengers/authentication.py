from rest_framework import authentication, exceptions

from .models import GuestPassenger

GUEST_AUTH_KEYWORD = "Guest"


class GuestPrincipal:
    """``request.user`` for a guest passenger. Never staff, never a driver."""

    is_authenticated = True
    is_anonymous = False
    is_active = True
    is_staff = False
    is_superuser = False
    is_guest = True
    is_driver = False

    def __init__(self, guest: GuestPassenger):
        self.guest = guest
        self.pk = guest.pk
        self.id = guest.pk

    def __str__(self):
        return str(self.guest)


class GuestTokenAuthentication(authentication.BaseAuthentication):
    """``Authorization: Guest g1.<guest_id>.<secret>``"""

    def authenticate(self, request):
        header = authentication.get_authorization_header(request).decode("latin-1")
        if not header:
            return None
        parts = header.split()
        if len(parts) != 2 or parts[0] != GUEST_AUTH_KEYWORD:
            return None
        guest = GuestPassenger.from_token(parts[1])
        if guest is None:
            raise exceptions.AuthenticationFailed("invalid guest token", code="guest_token_invalid")
        if guest.is_blocked:
            raise exceptions.AuthenticationFailed("guest blocked", code="guest_blocked")
        guest.touch()
        return GuestPrincipal(guest), guest

    def authenticate_header(self, request):
        return GUEST_AUTH_KEYWORD
