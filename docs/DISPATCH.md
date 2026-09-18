# Dispatch — RETIRED

**This subsystem no longer exists in the product.** The app is a presence-only
live map now: passengers press "أنا هون" to become visible to drivers, and
drivers press "ابدأ السيرفس" to see active passengers. There is no
driver-assignment, offer, claim, or pickup-navigation concept. See
`docs/ARCHITECTURE.md` and `docs/CURRENT_STATE.md` for the current product
and architecture.

This file is kept only so a future agent who finds a reference to "offer",
"acknowledge", "dispatch", or "pickup navigation" in old comments, DB columns,
or commit history understands what it was and that it was deliberately
removed, not merely broken.

## What existed, briefly

A server-side nearest-driver matching system: PostGIS shortlisted candidate
drivers, `common/osrm.py`'s OSRM `/table` call ranked them by real road ETA,
the top candidate got an exclusive 15-second `DriverOffer` (enforced by a
partial unique index, `uniq_pending_offer_per_request`), and accepting
(`acknowledge_request`) moved the request `WAITING → ACKNOWLEDGED →
PICKED_UP`. A later revision added "manual claim" (a driver who previously
held and lost an offer could reclaim it) and a marker-visibility/exclusivity
split (every eligible driver saw the marker; only the offer holder could act
on it).

## Why it was removed

The product goal changed: a simple real-time presence map ("where are the
service cars" / "where are passengers waiting") rather than an Uber-style
ride-dispatch system. Driver assignment, offer exclusivity, and pickup
navigation added significant complexity (OSRM matrix calls, 15-second timers,
race-safe offer bookkeeping, a second navigation subsystem) that the
simplified product does not need.

## What happened to the code and data

* `backend/dispatch/service.py`, `candidates.py`, `views.py`, `urls.py`,
  `serializers.py`, the whole `backend/navigation/` app, and all
  dispatch/pickup-nav REST endpoints were deleted outright.
* `backend/dispatch/models.py` (the `DriverOffer` model) and its migration
  are **intentionally retained, unused** — the table stays in the database
  for historical inspection (read-only in the admin) rather than risk a
  destructive migration. Nothing in the current runtime reads or writes it.
* `passengers.PassengerRequest.acknowledged_by`, `acknowledged_at`,
  `picked_up_at`, `dispatch_started_at`, and `drivers.Driver.last_assigned_at`
  are likewise retained-but-dead columns. A request now only ever moves
  `WAITING → CANCELLED` / `WAITING → EXPIRED`.
* Flutter's offer card, offer banner, pickup-navigation panel/provider,
  passenger ETA provider, reroute policy, and the `DriverOffer`/`PickupRoute`
  models were deleted.
* Realtime event types `passenger_offer`, `passenger_offer_expired`,
  `passenger_offer_revoked`, `passenger_offer_status`, `passenger_acknowledged`,
  `passenger_picked_up`, and `searching_driver` no longer exist. See
  `docs/REALTIME.md` for the current (smaller) event catalogue.

Do not resurrect any of this by pattern-matching old code — the product does
not want it back.
