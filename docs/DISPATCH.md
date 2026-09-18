# Dispatch — nearest-driver assignment

Owns: who gets offered a waiting passenger, when it moves to the next
candidate, and what "eligible" means. Read this before touching anything in
`backend/dispatch/` or the offer-related parts of `backend/passengers/lifecycle.py`.

Not this file: marker *visibility* to non-holder drivers (that's a separate,
deliberate rule — see "Visibility vs. exclusivity" below and `REALTIME.md`).

## Flow

```
"أنا هون" (wait_here)
   └─▶ start_dispatch          searching_driver  → passenger
           └─▶ offer_next      passenger_offer   → one driver only (targeted)
                   ├─ accept   passengers.lifecycle.acknowledge_request
                   ├─ decline  ──┐
                   └─ timeout  ──┴─▶ offer_next (next ranked driver)
```

Key functions, all in `backend/dispatch/`:

* `candidates.py::eligible_drivers` — PostGIS shortlist (top `CANDIDATE_POOL_SIZE`,
  default 5, nearest-first by geodesic distance). Eligibility here is: same
  service, same direction, on shift, `last_seen` fresh, `available_seats > 0`,
  location inside the service-area polygon, not already carrying another
  active passenger.
* `candidates.py::rank_candidates` — turns the shortlist into real road ETAs
  with **one** `common/osrm.py::table` call (never one `/route` call per
  driver). Falls back to geodesic ranking (`ranking_source=straight_line`) if
  OSRM is unreachable — the passenger's request is never failed because the
  router is down.
* `candidates.py::_order` / `_by_fairness` — shortest ETA wins; drivers within
  `FAIRNESS_TIE_SECONDS` of each other are then ordered by longest-idle
  (`Driver.last_assigned_at`). A clearly nearer driver can never be beaten by
  fairness.
* `service.py::offer_next` — creates the `DriverOffer` row for the top
  remaining candidate, inside `transaction.atomic()` with `select_for_update()`.
  Before doing that it calls `_reconcile_pending_offer`, which revokes an
  existing pending offer if it has expired or its driver is no longer
  eligible (`_driver_still_eligible`) — this is what stops one stale row from
  blocking the unique-offer slot forever.
* `service.py::decline`, `expire_due_offers`, `invalidate_ineligible_offers`,
  `redispatch_stalled` — the four ways a request moves to the next candidate
  (explicit decline, TTL timeout, holder went ineligible mid-offer, or a
  request left with no live offer at all).
* `service.py::mark_accepted` — called from `acknowledge_request` once the
  request actually transitions; records `Driver.last_assigned_at` for
  fairness.

## Data model

`dispatch.models.DriverOffer`: `request`, `driver`, `rank`, `eta_seconds`,
`distance_m`, `ranking_source` (`osrm_table` | `straight_line`), `status`
(`pending`/`accepted`/`declined`/`expired`/`cancelled`), `offered_at`,
`expires_at`, `resolution_reason`.

Deliberately **not** merged into `PassengerRequest.acknowledged_by` — offer
state (who is currently being asked) and acceptance state (who actually has
the passenger) are different questions with different lifetimes.

**The exclusivity invariant is a database constraint**, not application code:
`uniq_pending_offer_per_request` — a partial unique index on
`(request) WHERE status = 'pending'`. `acknowledge_request` re-checks the
holder under `select_for_update()` regardless of what any client believes.

## Visibility vs. exclusivity (read this before "fixing" a visibility bug)

Two independent questions, answered in two different places:

| Question | Where decided |
|---|---|
| Can this driver **see** the passenger's marker? | `passengers/serializers.py::DriverViewRequestSerializer._location_visible` — true for any driver inside the service area (same service/direction/on-shift), regardless of who holds the offer |
| Can this driver **act** on the passenger? | The `DriverOffer` row + `acknowledge_request`'s `select_for_update()` check. Only the current holder gets `200`; everyone else gets `409 not_offered` |

A non-holder driver sees the marker, `has_pending_offer=true`, but no
ETA/distance and no accept/decline controls (Flutter:
`frontend/lib/features/driver/widgets/passenger_offer_banner.dart::resolvePassengerOfferBanner`).
Once one driver accepts, the request disappears entirely from every other
driver's snapshot (`passengers/lifecycle.py::driver_snapshot` filters
ACKNOWLEDGED rows to `acknowledged_by = viewer`) — it stops being a generic
waiting passenger for anyone else.

Do not re-couple these two rules; that was the pre-visibility-change
behavior and was deliberately split apart. See `REALTIME.md` for how the
location actually reaches multiple drivers without a shared broadcast group
leaking it to everyone.

## Manual claim (a previous offer holder bypasses the current ranking)

A driver who once held (and lost, via timeout or decline) an offer for a
still-`WAITING` request may claim it again later through the exact same
"أنا جاي" action (`POST /api/v1/driver/passengers/{id}/acknowledge/`), even
though the automatic offer has since moved to another driver (or to nobody).
This is a deliberate exception to "only the current holder may accept" —
`passengers/lifecycle.py::acknowledge_request` tries the normal path first
(`dispatch_service.pending_offer_for`) and only falls back to manual claim
when that returns nothing:

* `dispatch_service.driver_had_offer(request, driver)` — the precondition: has
  this driver *ever* held any offer (pending or resolved) for this request?
  A driver who was never in the ranked order gets the ordinary `not_offered`
  rejection, same as before this feature existed — it is not a new error
  code.
* `dispatch_service.eligible_for_manual_claim(driver, request)` — the same
  live checks automatic dispatch requires (`_driver_still_eligible`: on
  shift, seats free, fresh GPS, inside the service area) plus "not already
  busy with another acknowledged passenger". Failing this raises the new
  `not_eligible_to_claim` error (409).
* `dispatch_service.claim_manually(driver, request)` — atomically resolves
  the bookkeeping: revokes any other driver's currently-pending offer
  (`resolution_reason="manual_claim_override"`, and that driver is sent
  `passenger_offer_revoked`), supersedes the claiming driver's own stale
  pending row if one somehow still exists, and creates a fresh accepted
  `DriverOffer` (`rank=0`, `ranking_source=straight_line`,
  `resolution_reason="manual_claim"`) recording the claim. Must be called
  with the request already locked (`select_for_update()`) by the caller,
  which then performs the actual `WAITING → ACKNOWLEDGED` transition in the
  same transaction — the two halves commit or roll back together, and the
  existing Driver → PassengerRequest lock ordering is preserved.

Race safety: because `acknowledge_request` locks the `PassengerRequest` row
before deciding which path applies, two drivers racing a manual claim on the
same request serialize through that lock exactly like a normal accept race —
only one succeeds, and the loser sees `already_acknowledged`. Manual claim
never touches OSRM ranking, the 15 s offer timeout, nearest-driver ordering,
service-area filtering, marker visibility, or pickup navigation — the
claiming driver enters the same acknowledged/pickup-navigation flow as any
normal accept.

Flutter surface: `PassengerRequest.previouslyOfferedToMe` (from the new
`previously_offered_to_me` serializer field —
`passengers/serializers.py::DriverViewRequestSerializer.get_previously_offered_to_me`,
same annotate-with-fallback-query pattern as `has_pending_offer`) drives a
new `PassengerOfferBanner.canManualClaim` state in
`frontend/lib/features/driver/widgets/passenger_offer_banner.dart`, which
shows the same "أنا جاي" button as `offeredToMe` (calling the same
`acknowledgePassenger` action) — the driver never sees a different button
for the two cases, only a small note explaining why.

Tests: `backend/tests/test_manual_claim.py` covers timeout → claim, decline →
claim, current-holder revocation (+ event delivery), never-offered rejection,
each eligibility-failure cause separately, and a concurrent-claim race with
exactly one winner. `frontend/test/dispatch/dispatch_test.dart` covers the
new banner state and `previouslyOfferedToMe` parsing.

## Settings (`backend/config/settings.py::DISPATCH`)

| Key | Default | Meaning |
|---|---|---|
| `OFFER_TIMEOUT_SECONDS` | 15 | how long one driver holds an exclusive offer |
| `CANDIDATE_POOL_SIZE` | 5 | drivers shortlisted before the OSRM matrix call |
| `FAIRNESS_TIE_SECONDS` | 45 | ETA window within which fairness decides |
| `REDISPATCH_INTERVAL_SECONDS` | 30 | before a stalled request starts a fresh round |

Because offer timeouts are measured in seconds, the scheduler must run far
more often than the 30 s request-expiry sweep — see `docs/DEV_TESTING.md`
for the `run_scheduler --interval` used in dev.

## Tests

`backend/tests/test_dispatch.py` (eligibility, ranking, exclusivity,
hand-off, reconciliation of stale offers) and
`backend/tests/test_passenger_visibility.py` (the visibility-vs-exclusivity
matrix specifically). See `CURRENT_STATE.md` for current counts.
