"""Nearest-driver dispatch: who gets offered a waiting passenger, and when.

    passenger presses "أنا هون"
        └─▶ start_dispatch          searching_driver → passenger
                └─▶ offer_next      passenger_offer  → one driver only
                        ├─ accept   (passengers.lifecycle.acknowledge_request)
                        ├─ decline  ──┐
                        └─ timeout  ──┴─▶ offer_next (next ranked driver)

The pending offer is the *only* permission to accept: `acknowledge_request`
refuses any driver who is not holding it, so a second driver can never claim a
passenger that was offered to someone else. The uniqueness constraint
`uniq_pending_offer_per_request` makes that a database guarantee rather than an
application convention.

Offers never move the request's own status; acceptance does, in the existing
atomic transition.
"""

import logging

from datetime import timedelta

from django.conf import settings
from django.db import IntegrityError, transaction
from django.utils import timezone

from drivers.models import Driver
from passengers.models import RequestStatus
from realtime.groups import guest_group, passengers_group, user_group
from realtime.publisher import EventType, Topic, publish_event
from services.geometry import service_area_polygon

from .candidates import offered_driver_ids, rank_candidates
from .models import DriverOffer, OfferStatus, RankingSource

logger = logging.getLogger(__name__)


# --- events -------------------------------------------------------------------


def _notify_driver(offer: DriverOffer, event_type: str, request, *, reason=None, with_request=True):
    """Send an offer event to exactly one driver's own control group.

    This is the one channel allowed to carry the passenger's exact pickup
    point: it is addressed to a single ``user_<id>`` group, so unlike the
    partition-wide broadcasts nothing here can leak to another driver.
    """
    from passengers.serializers import DriverViewRequestSerializer

    data = dict(offer.as_event_payload())
    if with_request:
        # This driver holds the active offer: they see the passenger's exact
        # point regardless of the general in-area visibility rule.
        context = {"viewer_driver_id": offer.driver_id, "viewer_in_area": True}
        data["request"] = DriverViewRequestSerializer(request, context=context).data
    publish_event(
        user_group(offer.driver.user_id),
        topic=Topic.PASSENGERS,
        event_type=event_type,
        service_id=request.service_id,
        direction=request.direction,
        data=data,
        reason=reason,
    )


def _notify_passenger(request, event_type: str, data: dict, *, reason=None):
    publish_event(
        guest_group(request.passenger_id),
        topic=Topic.MY_REQUESTS,
        event_type=event_type,
        service_id=request.service_id,
        direction=request.direction,
        data=data,
        reason=reason,
    )


def _searching(request, *, attempt: int):
    _notify_passenger(
        request,
        EventType.SEARCHING_DRIVER,
        {"id": str(request.id), "status": request.status, "attempt": attempt},
    )


def _publish_partition_update(request):
    """Refresh ``has_pending_offer`` for every driver in the partition.

    A distinct event type from the request's own ``passenger_updated`` (which
    carries a real data change, e.g. a refreshed pickup point): this carries
    only the offer-existence flag, sent to the whole partition group, never to
    one driver, so a driver who isn't the holder can tell "someone else has
    this" apart from "nobody has this yet" without learning anything about the
    other driver.
    """
    has_pending = DriverOffer.objects.filter(
        request=request, status=OfferStatus.PENDING, expires_at__gt=timezone.now()
    ).exists()
    publish_event(
        passengers_group(request.service_id, request.direction),
        topic=Topic.PASSENGERS,
        event_type=EventType.PASSENGER_OFFER_STATUS,
        service_id=request.service_id,
        direction=request.direction,
        data={"id": str(request.id), "has_pending_offer": has_pending},
    )


# --- dispatch -----------------------------------------------------------------


def start_dispatch(request) -> DriverOffer | None:
    """Begin looking for the nearest driver for a freshly created request."""
    if request.status != RequestStatus.WAITING:
        return None
    if request.dispatch_started_at is None:
        request.dispatch_started_at = timezone.now()
        request.save(update_fields=["dispatch_started_at", "updated_at"])
    _searching(request, attempt=1)
    return offer_next(request)


def _driver_still_eligible(driver, request) -> bool:
    """Re-check dispatch eligibility for a driver already holding a pending offer.

    Mirrors the conditions in ``candidates.eligible_drivers`` (same partition,
    on shift, seats free, fresh GPS, inside the service area) but as a
    single-driver, post-hoc check: an offer can go stale between the moment it
    was created and the moment it is acted on, without any event ever
    resolving it, if its driver goes offline, runs out of seats, or drifts
    outside the covered streets while the offer itself has not yet expired.
    """
    if driver.service_id != request.service_id or driver.direction != request.direction:
        return False
    if not driver.is_on_shift:
        return False
    if driver.available_seats <= 0:
        return False
    if driver.location is None or driver.last_seen is None:
        return False
    cutoff = timezone.now() - timedelta(seconds=settings.TRANSPORT["DRIVER_ACTIVE_SECONDS"])
    if driver.last_seen < cutoff:
        return False
    polygon = service_area_polygon(request.service)
    if polygon is not None and not polygon.covers(driver.location):
        return False
    return True


def _reconcile_pending_offer(request) -> bool:
    """True when a currently valid pending offer already exists for ``request``.

    The partial unique index allows at most one PENDING offer per request, so
    treating a merely-existing pending offer as authoritative -- without first
    checking that it is still live -- would let one stale row block dispatch
    indefinitely: nothing else could ever create a replacement offer, and the
    request would sit WAITING forever even with a perfectly eligible driver
    available. This revokes anything stale (expired, or whose driver went
    offline / ran out of seats / drifted outside the area) before treating
    "someone has this" as true, so a real candidate is never starved by a row
    nobody can act on any more.
    """
    with transaction.atomic():
        offer = (
            DriverOffer.objects.select_for_update()
            .select_related("driver")
            .filter(request=request, status=OfferStatus.PENDING)
            .first()
        )
        if offer is None:
            return False
        if offer.expires_at <= timezone.now():
            _resolve(offer, OfferStatus.EXPIRED, "timeout")
            _notify_driver(offer, EventType.PASSENGER_OFFER_EXPIRED, request, reason="timeout", with_request=False)
            return False
        if not _driver_still_eligible(offer.driver, request):
            _resolve(offer, OfferStatus.CANCELLED, "driver_ineligible")
            _notify_driver(offer, EventType.PASSENGER_OFFER_REVOKED, request, reason="driver_ineligible", with_request=False)
            return False
        return True


def offer_next(request, *, exclude_driver_ids=(), retry_round: bool = False) -> DriverOffer | None:
    """Offer the request to the best remaining candidate, or give up this round.

    Ranking happens outside the transaction (it makes an HTTP call to OSRM);
    the winning candidate is then re-validated under a row lock before the
    offer row is written, so a driver who went offline meanwhile is skipped.

    Within one round each driver is tried at most once. ``retry_round`` starts a
    fresh round, where drivers who declined or timed out earlier are eligible
    again (they may since have finished a trip or moved closer).
    """
    if request.status != RequestStatus.WAITING or not request.is_active:
        return None

    if _reconcile_pending_offer(request):
        return None  # a valid offer already stands; nothing to change

    already_tried = set() if retry_round else offered_driver_ids(request)
    already_tried |= {str(d) for d in exclude_driver_ids}
    candidates = rank_candidates(request, exclude_driver_ids=already_tried)
    if not candidates:
        _no_candidates(request)
        _publish_partition_update(request)
        return None

    ttl = settings.DISPATCH["OFFER_TIMEOUT_SECONDS"]
    for rank, candidate in enumerate(candidates, start=1):
        try:
            with transaction.atomic():
                locked = (
                    request.__class__.objects.select_for_update()
                    .filter(pk=request.pk, status=RequestStatus.WAITING)
                    .first()
                )
                if locked is None or not locked.is_active:
                    return None
                if DriverOffer.objects.filter(request=locked, status=OfferStatus.PENDING).exists():
                    return None  # another worker is already offering this request
                driver = Driver.objects.filter(pk=candidate.driver_id).first()
                if driver is None or not driver.is_on_shift or driver.available_seats <= 0:
                    continue
                now = timezone.now()
                offer = DriverOffer.objects.create(
                    request=locked,
                    driver=driver,
                    rank=rank,
                    eta_seconds=candidate.eta_seconds,
                    distance_m=candidate.distance_m,
                    ranking_source=candidate.ranking_source,
                    offered_at=now,
                    expires_at=now + timedelta(seconds=ttl),
                )
                _notify_driver(offer, EventType.PASSENGER_OFFER, locked)
                _publish_partition_update(locked)
                return offer
        except IntegrityError:
            # Lost the race for the single pending-offer slot: nothing to do.
            logger.info("pending offer already exists for request %s", request.pk)
            return None
    _no_candidates(request)
    _publish_partition_update(request)
    return None


def notify_holder_of_request_update(request):
    """The passenger refreshed their exact point while still WAITING.

    The partition-wide ``passenger_updated`` broadcast never carries a
    location (see ``DriverViewRequestSerializer._location_visible``), so the
    driver currently holding the offer -- who legitimately needs the new
    point -- is told directly over their own targeted channel instead.
    """
    offer = DriverOffer.objects.pending().filter(request=request).first()
    if offer is None:
        return
    _notify_driver(offer, EventType.PASSENGER_UPDATED, request)


def _no_candidates(request):
    """Nobody suitable right now. The request stays WAITING and is retried."""
    _notify_passenger(
        request,
        EventType.SEARCHING_DRIVER,
        {"id": str(request.id), "status": request.status, "no_candidates": True},
    )


def _resolve(offer: DriverOffer, status: str, reason: str) -> DriverOffer:
    offer.status = status
    offer.responded_at = timezone.now()
    offer.resolution_reason = reason
    offer.save(update_fields=["status", "responded_at", "resolution_reason"])
    return offer


# --- driver responses ---------------------------------------------------------


def pending_offer_for(request, driver) -> DriverOffer | None:
    """The live offer this driver holds for the request, if any (locking)."""
    return (
        DriverOffer.objects.select_for_update()
        .filter(request=request, driver=driver, status=OfferStatus.PENDING, expires_at__gt=timezone.now())
        .first()
    )


# --- manual claim (a previous offer holder bypasses the current ranking) -----


def driver_had_offer(request, driver) -> bool:
    """True if ``driver`` has ever held any offer (pending or resolved) for
    ``request`` -- the precondition for a manual claim. A driver who was
    never in the ranked order for this passenger may not use this path no
    matter how eligible they currently are.
    """
    return DriverOffer.objects.filter(request=request, driver=driver).exists()


def eligible_for_manual_claim(driver, request) -> bool:
    """Same physical/operational eligibility automatic dispatch requires
    (``_driver_still_eligible``), plus the "not already busy" check
    ``candidates.eligible_drivers`` applies at shortlist time -- a manual
    claim must never let a driver take on two passengers at once.
    """
    if not _driver_still_eligible(driver, request):
        return False
    from passengers.models import RequestStatus as _RequestStatus

    busy = (
        driver.acknowledged_requests.filter(status=_RequestStatus.ACKNOWLEDGED, expires_at__gt=timezone.now())
        .exclude(pk=request.pk)
        .exists()
    )
    return not busy


def claim_manually(driver, request) -> DriverOffer:
    """Atomically hand ``request`` to ``driver`` outside the current ranked
    order, because ``driver`` previously held (and lost, via timeout or
    decline) an offer for it.

    Must be called with ``request`` already locked by the caller
    (``select_for_update()``) and its status already confirmed WAITING, plus
    ``driver_had_offer`` / ``eligible_for_manual_claim`` already checked --
    this only settles the offer bookkeeping; the caller
    (``passengers.lifecycle.acknowledge_request``) performs the actual
    WAITING -> ACKNOWLEDGED transition in the same transaction, so the two
    halves commit or roll back together.
    """
    other = (
        DriverOffer.objects.select_for_update()
        .select_related("driver")
        .filter(request=request, status=OfferStatus.PENDING)
        .exclude(driver=driver)
        .first()
    )
    if other is not None:
        _resolve(other, OfferStatus.CANCELLED, "manual_claim_override")
        _notify_driver(
            other, EventType.PASSENGER_OFFER_REVOKED, request, reason="manual_claim_override", with_request=False
        )
    # Supersede this driver's own pending offer if it is somehow still live
    # (e.g. declining and manually claiming in the same instant) -- the row
    # created below is the authoritative record of this acceptance.
    DriverOffer.objects.filter(request=request, driver=driver, status=OfferStatus.PENDING).update(
        status=OfferStatus.CANCELLED, responded_at=timezone.now(), resolution_reason="manual_claim"
    )
    now = timezone.now()
    offer = DriverOffer.objects.create(
        request=request,
        driver=driver,
        rank=0,
        eta_seconds=None,
        distance_m=None,
        ranking_source=RankingSource.STRAIGHT_LINE,
        status=OfferStatus.ACCEPTED,
        offered_at=now,
        expires_at=now,
        responded_at=now,
        resolution_reason="manual_claim",
    )
    Driver.objects.filter(pk=driver.id).update(last_assigned_at=now)
    return offer


def mark_accepted(offer: DriverOffer):
    """Called from the acknowledge transaction once the request actually moved."""
    _resolve(offer, OfferStatus.ACCEPTED, "accepted")
    Driver.objects.filter(pk=offer.driver_id).update(last_assigned_at=timezone.now())


def decline(driver, request_id) -> None:
    """Driver pressed "تخطي": release the offer and move to the next candidate."""
    with transaction.atomic():
        offer = (
            DriverOffer.objects.select_for_update()
            .select_related("request")
            .filter(request_id=request_id, driver=driver, status=OfferStatus.PENDING)
            .first()
        )
        if offer is None:
            return None
        _resolve(offer, OfferStatus.DECLINED, "declined")
        request = offer.request
    # Outside the transaction: ranking calls OSRM and must not hold row locks.
    offer_next(request)


def cancel_offers(request, reason: str) -> int:
    """Terminal request state: withdraw any live offer and tell the driver."""
    offers = list(
        DriverOffer.objects.select_related("driver").filter(request=request, status=OfferStatus.PENDING)
    )
    for offer in offers:
        _resolve(offer, OfferStatus.CANCELLED, reason)
        _notify_driver(offer, EventType.PASSENGER_OFFER_REVOKED, request, reason=reason, with_request=False)
    return len(offers)


# --- scheduled sweep ----------------------------------------------------------


def expire_due_offers(limit: int = 200) -> int:
    """Time out unanswered offers and pass each request to the next driver."""
    now = timezone.now()
    due_ids = list(DriverOffer.objects.due(now).values_list("id", flat=True)[:limit])
    advanced = []
    for offer_id in due_ids:
        with transaction.atomic():
            offer = (
                DriverOffer.objects.select_for_update(skip_locked=True)
                .select_related("request", "driver")
                .filter(pk=offer_id, status=OfferStatus.PENDING)
                .first()
            )
            if offer is None:
                continue
            _resolve(offer, OfferStatus.EXPIRED, "timeout")
            _notify_driver(offer, EventType.PASSENGER_OFFER_EXPIRED, offer.request, reason="timeout", with_request=False)
            advanced.append(offer.request)
    for request in advanced:
        request.refresh_from_db()
        offer_next(request)
    return len(advanced)


def invalidate_ineligible_offers(limit: int = 200) -> int:
    """Catch an offer holder who became ineligible before their offer expired.

    ``offer_next`` reconciles a stale offer only when something calls it for
    that particular request (a decline, a timeout, a new "أنا هون" elsewhere in
    the partition). A driver who goes offline, runs out of seats, or leaves
    the service area mid-offer would otherwise sit unnoticed until the offer's
    own TTL lapses, leaving the passenger waiting on a driver who is not
    coming. This sweep checks every live pending offer directly and hands the
    request on immediately when its holder no longer qualifies.
    """
    now = timezone.now()
    pending_ids = list(DriverOffer.objects.pending(now).values_list("id", flat=True)[:limit])
    advanced = []
    for offer_id in pending_ids:
        with transaction.atomic():
            offer = (
                DriverOffer.objects.select_for_update(skip_locked=True)
                .select_related("driver", "request", "request__service")
                .filter(pk=offer_id, status=OfferStatus.PENDING)
                .first()
            )
            if offer is None or _driver_still_eligible(offer.driver, offer.request):
                continue
            _resolve(offer, OfferStatus.CANCELLED, "driver_ineligible")
            _notify_driver(offer, EventType.PASSENGER_OFFER_REVOKED, offer.request, reason="driver_ineligible", with_request=False)
            advanced.append(offer.request)
    for request in advanced:
        request.refresh_from_db()
        offer_next(request)
    return len(advanced)


def dispatch_partition(service_id, direction, limit: int = 25) -> int:
    """Offer any unassigned waiting passengers in one partition.

    Called when a driver comes on shift: a passenger who was waiting with no
    eligible driver should be offered to the one that just appeared, rather
    than waiting for the next scheduler sweep.
    """
    from passengers.models import PassengerRequest

    waiting = (
        PassengerRequest.objects.active()
        .filter(service_id=service_id, direction=direction, status=RequestStatus.WAITING)
        .exclude(offers__status=OfferStatus.PENDING)
        .select_related("service")
        .order_by("created_at")[:limit]
    )
    return sum(1 for req in waiting if offer_next(req, retry_round=True) is not None)


def redispatch_stalled(limit: int = 100) -> int:
    """Retry requests left waiting with no live offer (e.g. everyone declined).

    Without this a passenger whose whole shortlist timed out would wait
    forever; drivers who come online later get a chance on the next sweep.
    """
    from passengers.models import PassengerRequest

    now = timezone.now()
    retry_after = timedelta(seconds=settings.DISPATCH["REDISPATCH_INTERVAL_SECONDS"])
    stalled = (
        PassengerRequest.objects.active(now)
        .filter(status=RequestStatus.WAITING, dispatch_started_at__isnull=False)
        .exclude(offers__status=OfferStatus.PENDING)
        .select_related("service")
        .order_by("created_at")[:limit]
    )
    count = 0
    for request in stalled:
        last_offer = request.offers.order_by("-offered_at").first()
        if last_offer is not None and now - last_offer.offered_at < retry_after:
            continue
        # A new round: drivers who declined earlier are eligible again.
        if offer_next(request, retry_round=True) is not None:
            count += 1
    return count
