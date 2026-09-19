import hashlib
import secrets
import uuid

from django.contrib.gis.db import models
from django.utils import timezone

from common.choices import Direction

GUEST_TOKEN_PREFIX = "g1"


class GuestPassenger(models.Model):
    """Server identity for a passenger who never signs up.

    The app stores an opaque token issued by the server. Only a SHA-256 hash of
    its secret part is kept here, so a database leak does not leak sessions and
    a client-chosen installation id alone can never impersonate a passenger.
    """

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    # Informational only (never used to authenticate or look up a guest).
    installation_id = models.UUIDField("معرّف التثبيت")
    secret_hash = models.CharField(max_length=64)
    platform = models.CharField(max_length=16, blank=True)
    is_blocked = models.BooleanField("محظور", default=False)
    created_at = models.DateTimeField(auto_now_add=True)
    last_seen_at = models.DateTimeField(default=timezone.now, db_index=True)

    class Meta:
        verbose_name = "راكب (جلسة ضيف)"
        verbose_name_plural = "الركاب (جلسات ضيف)"

    def __str__(self):
        return f"guest {str(self.id)[:8]}"

    @staticmethod
    def hash_secret(secret: str) -> str:
        return hashlib.sha256(secret.encode("utf-8")).hexdigest()

    @classmethod
    def create_with_token(cls, installation_id, platform: str = "") -> tuple["GuestPassenger", str]:
        secret = secrets.token_urlsafe(32)
        guest = cls.objects.create(installation_id=installation_id, secret_hash=cls.hash_secret(secret), platform=platform[:16])
        return guest, f"{GUEST_TOKEN_PREFIX}.{guest.id}.{secret}"

    @classmethod
    def from_token(cls, token: str | None) -> "GuestPassenger | None":
        if not token or not isinstance(token, str):
            return None
        parts = token.split(".")
        if len(parts) != 3 or parts[0] != GUEST_TOKEN_PREFIX:
            return None
        try:
            guest_id = uuid.UUID(parts[1])
        except ValueError:
            return None
        guest = cls.objects.filter(pk=guest_id).first()
        if guest is None:
            return None
        if not secrets.compare_digest(guest.secret_hash, cls.hash_secret(parts[2])):
            return None
        return guest

    def touch(self):
        now = timezone.now()
        # Avoid a write on every request; minute resolution is plenty for retention.
        if (now - self.last_seen_at).total_seconds() > 60:
            GuestPassenger.objects.filter(pk=self.pk).update(last_seen_at=now)
            self.last_seen_at = now


class RequestStatus(models.TextChoices):
    WAITING = "waiting", "بانتظار سائق"
    CANCELLED = "cancelled", "ملغى"
    EXPIRED = "expired", "منتهي"


ACTIVE_STATUSES = (RequestStatus.WAITING,)
TERMINAL_STATUSES = (RequestStatus.CANCELLED, RequestStatus.EXPIRED)


class PassengerRequestQuerySet(models.QuerySet):
    def active(self, now=None):
        """Active = waiting AND not past expiry (even before the expiry job runs)."""
        return self.filter(status__in=ACTIVE_STATUSES, expires_at__gt=now or timezone.now())

    def in_partition(self, service_id, direction):
        return self.filter(service_id=service_id, direction=direction)


class PassengerRequest(models.Model):
    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    passenger = models.ForeignKey(GuestPassenger, on_delete=models.CASCADE, related_name="requests")
    service = models.ForeignKey("services.Service", on_delete=models.PROTECT, related_name="passenger_requests")
    direction = models.CharField(max_length=8, choices=Direction.choices)
    # Exact submitted pickup point (no rounding).
    location = models.PointField(srid=4326)
    status = models.CharField(max_length=16, choices=RequestStatus.choices, default=RequestStatus.WAITING)

    # "أنا جاي": a lightweight, manual intent signal -- NOT a dispatch lifecycle
    # (the request is still just WAITING/CANCELLED/EXPIRED). It means "this
    # driver has declared they are heading to this passenger". At most one driver
    # per passenger (enforced under a row lock in lifecycle.approach_request) and
    # at most one passenger per driver (partial unique index below). Cleared
    # whenever the request ends or the driver stops being a valid approacher.
    approaching_driver = models.ForeignKey(
        "drivers.Driver", null=True, blank=True, on_delete=models.SET_NULL, related_name="approaching_requests"
    )
    approaching_at = models.DateTimeField(null=True, blank=True)

    cancelled_at = models.DateTimeField(null=True, blank=True)
    expired_at = models.DateTimeField(null=True, blank=True)

    expires_at = models.DateTimeField()
    created_at = models.DateTimeField(auto_now_add=True)
    updated_at = models.DateTimeField(auto_now=True)

    objects = PassengerRequestQuerySet.as_manager()

    class Meta:
        verbose_name = "طلب انتظار"
        verbose_name_plural = "طلبات الانتظار"
        ordering = ("created_at",)
        constraints = [
            # One active request per passenger + service + direction, enforced by PostgreSQL.
            models.UniqueConstraint(
                fields=["passenger", "service", "direction"],
                condition=models.Q(status="waiting"),
                name="uniq_active_request_per_passenger_partition",
            ),
            # A driver can be heading to only one waiting passenger at a time.
            models.UniqueConstraint(
                fields=["approaching_driver"],
                condition=models.Q(status="waiting", approaching_driver__isnull=False),
                name="uniq_driver_approaching_one_waiting_request",
            ),
            models.CheckConstraint(condition=models.Q(status__in=RequestStatus.values), name="request_status_valid"),
            models.CheckConstraint(condition=models.Q(direction__in=Direction.values), name="request_direction_valid"),
        ]
        # Partial indexes: active rows are a tiny fraction of the table, so the
        # hot paths never touch terminal history.
        #   passenger current request → uniq_active_request_per_passenger_partition
        #   location                  → GiST (spatial_index=True, automatic)
        indexes = [
            # Driver snapshot: one partition's active, unexpired requests.
            models.Index(
                fields=["service", "direction", "expires_at"],
                condition=models.Q(status="waiting"),
                name="request_partition_active_idx",
            ),
            # Expiry job: active rows whose expires_at passed.
            models.Index(
                fields=["expires_at"],
                condition=models.Q(status="waiting"),
                name="request_active_expiry_idx",
            ),
            # Retention cleanup: old terminal rows.
            models.Index(
                fields=["updated_at"],
                condition=models.Q(status__in=["cancelled", "expired"]),
                name="request_terminal_updated_idx",
            ),
        ]

    def __str__(self):
        return f"{self.get_status_display()} {str(self.id)[:8]}"

    @property
    def is_active(self) -> bool:
        return self.status == RequestStatus.WAITING and self.expires_at > timezone.now()
