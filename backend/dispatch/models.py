"""Legacy dispatch data model.

The dispatch subsystem (nearest-driver offers, exclusivity, manual claim) was
removed from the product -- see docs/DISPATCH.md. This table and its rows are
intentionally retained (not dropped, to avoid schema churn on existing dev/
prod databases) but nothing in the current runtime creates, reads, or writes
a ``DriverOffer`` anymore. Kept read-only in the admin for historical
inspection only.
"""

import uuid

from django.db import models
from django.utils import timezone


class OfferStatus(models.TextChoices):
    PENDING = "pending", "معروض على السائق"
    ACCEPTED = "accepted", "قبله السائق"
    DECLINED = "declined", "تخطّاه السائق"
    EXPIRED = "expired", "انتهت مهلة العرض"
    CANCELLED = "cancelled", "أُلغي"


TERMINAL_OFFER_STATUSES = (
    OfferStatus.ACCEPTED,
    OfferStatus.DECLINED,
    OfferStatus.EXPIRED,
    OfferStatus.CANCELLED,
)


class RankingSource(models.TextChoices):
    OSRM_TABLE = "osrm_table", "زمن الطريق (OSRM)"
    STRAIGHT_LINE = "straight_line", "مسافة مباشرة (احتياطي)"


class DriverOfferQuerySet(models.QuerySet):
    def pending(self, now=None):
        return self.filter(status=OfferStatus.PENDING, expires_at__gt=now or timezone.now())

    def due(self, now=None):
        return self.filter(status=OfferStatus.PENDING, expires_at__lte=now or timezone.now())


class DriverOffer(models.Model):
    """One dispatch offer of a waiting request to exactly one driver.

    Offer state is kept entirely separate from the request's own acknowledgement:
    a PENDING offer is permission to accept, never an acceptance. Only the holder
    of the pending offer can move the request WAITING → ACKNOWLEDGED.
    """

    id = models.UUIDField(primary_key=True, default=uuid.uuid4, editable=False)
    request = models.ForeignKey(
        "passengers.PassengerRequest", on_delete=models.CASCADE, related_name="offers"
    )
    driver = models.ForeignKey("drivers.Driver", on_delete=models.CASCADE, related_name="offers")

    rank = models.PositiveSmallIntegerField("الترتيب", default=0)
    eta_seconds = models.FloatField("زمن الوصول (ثانية)", null=True, blank=True)
    distance_m = models.FloatField("المسافة (متر)", null=True, blank=True)
    ranking_source = models.CharField(
        "أساس الترتيب", max_length=16, choices=RankingSource.choices, default=RankingSource.OSRM_TABLE
    )

    status = models.CharField("الحالة", max_length=12, choices=OfferStatus.choices, default=OfferStatus.PENDING)
    offered_at = models.DateTimeField("وقت العرض", default=timezone.now)
    expires_at = models.DateTimeField("ينتهي في")
    responded_at = models.DateTimeField(null=True, blank=True)
    resolution_reason = models.CharField(max_length=32, blank=True)

    objects = DriverOfferQuerySet.as_manager()

    class Meta:
        verbose_name = "عرض على سائق"
        verbose_name_plural = "العروض على السائقين"
        ordering = ("-offered_at",)
        constraints = [
            # The core dispatch invariant: a request is offered to at most one
            # driver at a time, enforced by PostgreSQL rather than by app logic.
            models.UniqueConstraint(
                fields=["request"],
                condition=models.Q(status="pending"),
                name="uniq_pending_offer_per_request",
            ),
            models.CheckConstraint(condition=models.Q(status__in=OfferStatus.values), name="offer_status_valid"),
        ]
        indexes = [
            # Timeout sweep: pending offers whose deadline passed.
            models.Index(
                fields=["expires_at"],
                condition=models.Q(status="pending"),
                name="offer_pending_expiry_idx",
            ),
            # "Which offer is this driver currently holding?"
            models.Index(
                fields=["driver", "status"],
                name="offer_driver_status_idx",
            ),
            models.Index(fields=["request", "-offered_at"], name="offer_request_recent_idx"),
        ]

    def __str__(self):
        return f"offer {str(self.id)[:8]} → {self.driver_id} ({self.status})"

    @property
    def is_live(self) -> bool:
        return self.status == OfferStatus.PENDING and self.expires_at > timezone.now()

    def as_event_payload(self) -> dict:
        return {
            "offer_id": str(self.id),
            "request_id": str(self.request_id),
            "rank": self.rank,
            "eta_seconds": round(self.eta_seconds) if self.eta_seconds is not None else None,
            "distance_m": round(self.distance_m) if self.distance_m is not None else None,
            "ranking_source": self.ranking_source,
            "expires_at": self.expires_at.isoformat(),
        }
