"""Candidate driver selection: PostGIS shortlist → OSRM road ETA → ranking.

Two stages, deliberately in this order:

1. PostGIS narrows the whole fleet to a handful of *eligible* drivers ordered by
   geodesic distance. This is the cheap, indexed step and is the only one that
   touches the database.
2. OSRM /table turns that shortlist into real road travel times in a single
   request (never one /route call per driver), because straight-line proximity
   routinely picks the wrong driver: a taxi 300 m away across a valley can be
   ten minutes behind one 900 m away on the same street.

If OSRM is unavailable the shortlist is still usable: ranking falls back to the
geodesic distance from stage 1 and says so, rather than leaving the passenger
with no driver at all.
"""

import logging
from dataclasses import dataclass
from datetime import datetime, timedelta
from datetime import timezone as dt_timezone

from django.conf import settings
from django.contrib.gis.db.models.functions import Distance
from django.utils import timezone

from common import osrm
from drivers.models import Driver, DriverStatus
from passengers.models import RequestStatus
from services.geometry import service_area_polygon

from .models import OfferStatus, RankingSource

logger = logging.getLogger(__name__)


@dataclass(frozen=True)
class Candidate:
    driver_id: str
    eta_seconds: float | None
    distance_m: float | None
    straight_line_m: float
    last_assigned_at: object | None
    ranking_source: str

    @property
    def sort_eta(self) -> float:
        """Ranking key: road ETA when known, else a straight-line proxy."""
        if self.eta_seconds is not None:
            return self.eta_seconds
        return self.straight_line_m / _FALLBACK_SPEED_MPS


# Used only to place OSRM-unreachable drivers on the same scale as routed ones.
_FALLBACK_SPEED_MPS = 8.0  # ~29 km/h through town


def eligible_drivers(request, *, exclude_driver_ids=()):
    """Drivers allowed to receive an offer for ``request``, nearest first.

    Eligibility is entirely server-side and entirely in SQL: same route and
    direction, on shift, reporting recently, seats free, physically inside the
    service area, and not already committed to another passenger.
    """
    service = request.service
    cutoff = timezone.now() - timedelta(seconds=settings.TRANSPORT["DRIVER_ACTIVE_SECONDS"])
    qs = (
        Driver.objects.filter(
            service_id=request.service_id,
            direction=request.direction,
            location__isnull=False,
            last_seen__gte=cutoff,
            available_seats__gt=0,
        )
        .exclude(status=DriverStatus.OFFLINE)
        # Busy: already bringing another passenger in and not yet done.
        .exclude(
            acknowledged_requests__status=RequestStatus.ACKNOWLEDGED,
            acknowledged_requests__expires_at__gt=timezone.now(),
        )
    )
    if exclude_driver_ids:
        qs = qs.exclude(id__in=list(exclude_driver_ids))

    polygon = service_area_polygon(service)
    if polygon is not None:
        qs = qs.filter(location__coveredby=polygon)

    limit = settings.DISPATCH["CANDIDATE_POOL_SIZE"]
    return list(
        qs.annotate(straight_line=Distance("location", request.location))
        .order_by("straight_line")
        .only("id", "location", "last_assigned_at", "available_seats", "status")[:limit]
    )


def rank_candidates(request, *, exclude_driver_ids=()) -> list[Candidate]:
    """Shortlist drivers and order them by real driving time to the passenger."""
    drivers = eligible_drivers(request, exclude_driver_ids=exclude_driver_ids)
    if not drivers:
        return []

    destination = (request.location.x, request.location.y)
    origins = [(d.location.x, d.location.y) for d in drivers]
    legs = None
    try:
        legs = osrm.table(
            origins,
            destination,
            base_url=settings.NAVIGATION["OSRM_BASE_URL"],
            timeout=settings.NAVIGATION["OSRM_TIMEOUT_SECONDS"],
        )
    except osrm.OsrmError as exc:
        # Never fail the passenger's request because the router is down.
        logger.warning("dispatch ranking fell back to straight-line for request %s: %s", request.pk, exc)

    candidates = []
    for index, driver in enumerate(drivers):
        straight_line_m = float(driver.straight_line.m)
        leg = legs[index] if legs is not None and index < len(legs) else None
        candidates.append(
            Candidate(
                driver_id=str(driver.id),
                eta_seconds=leg.duration_s if leg else None,
                distance_m=leg.distance_m if leg else straight_line_m,
                straight_line_m=straight_line_m,
                last_assigned_at=driver.last_assigned_at,
                ranking_source=RankingSource.OSRM_TABLE if leg and leg.duration_s is not None else RankingSource.STRAIGHT_LINE,
            )
        )
    return _order(candidates)


def _order(candidates: list[Candidate]) -> list[Candidate]:
    """Shortest road ETA wins; fairness only separates near-equal candidates.

    Drivers whose ETAs are within ``FAIRNESS_TIE_SECONDS`` of each other are
    treated as equally suitable, and among those the one who has been waiting
    longest since their last assignment goes first. A clearly nearer driver is
    never overtaken on fairness grounds.
    """
    ordered = sorted(candidates, key=lambda c: c.sort_eta)
    tie_window = settings.DISPATCH["FAIRNESS_TIE_SECONDS"]
    if tie_window <= 0:
        return ordered

    result: list[Candidate] = []
    group: list[Candidate] = []
    for candidate in ordered:
        if group and candidate.sort_eta - group[0].sort_eta > tie_window:
            result.extend(_by_fairness(group))
            group = []
        group.append(candidate)
    result.extend(_by_fairness(group))
    return result


def _by_fairness(group: list[Candidate]) -> list[Candidate]:
    if len(group) < 2:
        return group
    # A driver who has never been assigned waits "longest" and so goes first.
    never_assigned = datetime.min.replace(tzinfo=dt_timezone.utc)
    return sorted(group, key=lambda c: (c.last_assigned_at or never_assigned, c.sort_eta))


def offered_driver_ids(request) -> set:
    """Drivers already tried for this request in the current dispatch round."""
    return set(
        str(driver_id)
        for driver_id in request.offers.exclude(status=OfferStatus.CANCELLED).values_list("driver_id", flat=True)
    )
