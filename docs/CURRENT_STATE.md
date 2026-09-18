# Current state

Snapshot, not history. Update this file after any substantial change instead
of appending to it forever — if a section grows stale, rewrite it, don't
accrete.

_Last updated: 2026-09-18._

## What currently works (verified, not just implemented)

* Full passenger lifecycle: guest session → "أنا هون" → nearest-driver offer
  → accept/decline/timeout hand-off → pickup navigation → "تم الالتقاط" /
  cancel / expiry, all realtime-synced, all covered by
  `backend/scripts/smoke_live_flow.py` and `smoke_dispatch.py` passing
  against a live server.
- Nearest-driver dispatch with real OSRM-table ranking, fairness
  tie-breaking, and database-enforced exclusivity (`DISPATCH.md`).
* Marker-visibility-vs-exclusivity split: every eligible in-area driver sees
  a waiting passenger's marker; only the offer holder can act on it
  (`DISPATCH.md`, `REALTIME.md`) — manually verified in a live 3-client
  session (Chrome driver A, Edge driver B, Android passenger).
* Manual claim: a driver who previously held (and lost, via timeout or
  decline) an offer for a still-waiting request can reclaim it later via the
  same "أنا جاي" action, bypassing whoever currently holds the automatic
  offer — atomically revoking that driver's offer in the process
  (`DISPATCH.md` "Manual claim"). Covered by
  `backend/tests/test_manual_claim.py` and the `resolvePassengerOfferBanner`/
  `previouslyOfferedToMe` tests in `frontend/test/dispatch/dispatch_test.dart`.
* Service-area polygon: blue bubble rendering, outside-area visual mask,
  camera framing + soft pan constraint, PostGIS eligibility filtering, and
  `outside_service_area` request validation all derived from one polygon
  (`MAPS_AND_GEO.md`) — visually confirmed by the operator.
* Real route geometry for the Ramallah ↔ Khirbat al-Tira service, built from
  77 verified waypoints via OSRM (334-point `route_geom`), plus a 34-street
  traced service-area network.

## Current manual-testing state

Last manual pass: 3-client scenario (2 browser drivers with the dev GPS
override at two distinct real route points, 1 Android passenger) completed
successfully after fixing two real bugs found during that session:
1. A themed `OutlinedButton` layout crash (`Size(double.infinity, ...)`
   reaching a bare `Row` child) was silently killing the entire offer-card
   render tree — see `DEV_TESTING.md`.
2. The driver offer stream only fetched `GET /driver/offer/` once at
   startup instead of on every WebSocket resubscribe, so an offer created
   while a socket was briefly down was lost until timeout — fixed in
   `frontend/lib/repositories/django/django_driver_repository.dart::watchOffer`.

Both are fixed and covered by tests (`offer_card_layout_test.dart`,
`offer_resync_test.dart`).

## Feature flags (live service: `ramallah-khirbat-al-tira`)

| Flag | Value | Notes |
|---|---|---|
| `Service.area_validation_enabled` | **True** | enabled after visual confirmation of the service-area bubble |
| `Service.corridor_validation_enabled` | **False** | intentionally off; independent of the area flag |
| `Service.route_verified` | True | |
| `DRIVER_SELF_REGISTRATION` | False (default) | operators provision drivers |

Check live values with `manage.py shell` — don't trust this table blindly if
it's been a while; these are meant to be flipped deliberately, so re-verify
before relying on them for a decision.

## Latest test counts

| Suite | Count | Command |
|---|---|---|
| Backend (`pytest`) | **202 passed** | includes `test_dispatch.py`, `test_passenger_visibility.py`, `test_manual_claim.py`, `test_location_privacy.py`, `test_websocket.py`, `test_service_area.py`, etc. |
| Flutter (`flutter test`) | **157 passed, 1 skipped** | skip is the opt-in live-backend flow test; `flutter analyze`: 0 issues |

Re-run both after any backend or Flutter change — do not assume these
numbers still hold once code has moved.

## Temporary dev-only overrides currently in the tree

| Override | File | Gate | Purpose |
|---|---|---|---|
| Fixed driver GPS | `frontend/lib/services/dev/dev_location_override.dart` | `kDebugMode` + `--dart-define=DEV_DRIVER_LAT/LNG` (opt-in per `flutter run`) | Let two browser sessions on one machine act as two distinct road positions for manual dispatch testing |

No other dev-only overrides currently exist. There is **no** server-side
dev-only code path — the GPS override is entirely client-side and compile-time.

## Known issues / open items

* `.env.example` documents port 5432 for Postgres; the actual local dev
  `.env` uses 5433 (portable devstack). Not a bug, just a documentation trap
  — see `DEV_TESTING.md`.
* Postgres/Redis for the portable devstack must be started manually every
  session; nothing auto-starts them, and a `runserver` process will hang
  (not error) if the DB port isn't actually listening.
* No outstanding known functional bugs at time of writing. If you find one,
  add it here with enough detail for the next agent to reproduce it, and
  remove the entry once fixed (don't leave stale "known issues").

## Uncommitted work

As of this snapshot there is uncommitted work in the tree beyond the last
commit (`d6c7cb3`) — the passenger-visibility change (`DISPATCH.md` /
`REALTIME.md` "visibility vs. exclusivity" split), the manual-claim feature
(`DISPATCH.md` "Manual claim"), and their tests. Run `git status` before
assuming the working tree matches the last commit.
