# Current state

Snapshot, not history. Update this file after any substantial change instead
of appending to it forever — if a section grows stale, rewrite it, don't
accrete.

_Last updated: 2026-09-18 (major product simplification: dispatch/offer/
pickup-navigation removed; presence-only live map; realtime latency
manually verified end-to-end)._

## What currently works (verified, not just implemented)

* Presence-only live map: passenger "أنا هون" → visible to every eligible
  driver in the partition; "إلغاء" or expiry removes them immediately.
  Driver "ابدأ السيرفس" → visible to every guest/driver client watching the
  service's fleet; "إنهاء السيرفس" or going stale removes them. No driver
  assignment, offer, claim, or pickup navigation exists any more — see
  "Major architectural change" below.
* Marker visibility is fully server-derived: every eligible in-area driver
  (same service, same direction, on shift) sees a WAITING passenger's exact
  marker; every eligible driver/passenger sees every active counterpart in
  their partition, with no "assigned to me" distinction (`REALTIME.md`).
* Service-area polygon: blue bubble rendering, outside-area visual mask,
  camera framing + soft pan constraint, PostGIS eligibility filtering, and
  `outside_service_area` request validation all derived from one polygon
  (`MAPS_AND_GEO.md`).
* Real route geometry for the Ramallah ↔ Khirbat al-Tira service, built from
  77 verified waypoints via OSRM (334-point `route_geom`, shown as static
  visual context only), plus a 34-street traced service-area network.
* Realtime latency: explicit actions ("أنا هون", "إلغاء", "ابدأ السيرفس",
  "إنهاء السيرفس", location updates) publish their WebSocket event
  synchronously on DB commit (`transaction.on_commit`), never waiting on the
  scheduler or a GPS heartbeat; Flutter applies every delta directly to
  keyed state with no full snapshot reload per event (`docs/REALTIME.md`
  "Latency"). Covered by `backend/tests/test_realtime_latency.py` and
  `frontend/test/realtime_latency_test.dart`. **Manually verified** in a
  live multi-client E2E session: "ابدأ السيرفس" made the driver appear on
  passenger maps nearly immediately, "إنهاء السيرفس" removed it nearly
  immediately, "أنا هون" made the passenger appear on matching driver maps
  nearly immediately, and "إلغاء" removed it nearly immediately — all
  without a manual refresh, scheduler wait, or heartbeat delay.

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
| Backend (`pytest`) | **110 passed** | includes `test_presence.py`, `test_realtime_latency.py`, `test_location_privacy.py`, `test_websocket.py`, `test_service_area.py`, `test_driver_flow.py`, etc. |
| Flutter (`flutter test`) | **95 passed** | `flutter analyze`: 0 issues; includes `realtime_latency_test.dart` (keyed-store immediacy) |

Re-run both after any backend or Flutter change — do not assume these
numbers still hold once code has moved.

## Temporary dev-only overrides currently in the tree

| Override | File | Gate | Purpose |
|---|---|---|---|
| Fixed driver GPS | `frontend/lib/services/dev/dev_location_override.dart` | `kDebugMode` + `--dart-define=DEV_DRIVER_LAT/LNG` (opt-in per `flutter run`) | Let two browser sessions on one machine act as two distinct road positions for manual multi-driver testing |

No other dev-only overrides currently exist. There is **no** server-side
dev-only code path — the GPS override is entirely client-side and compile-time.

## Known issues / open items

* `.env.example` documents port 5432 for Postgres; the actual local dev
  `.env` uses 5433 (portable devstack). Not a bug, just a documentation trap
  — see `DEV_TESTING.md`.
* Postgres/Redis for the portable devstack must be started manually every
  session; nothing auto-starts them, and a `runserver` process will hang
  (not error) if the DB port isn't actually listening.
* No outstanding known functional bugs at time of writing. Live manual
  multi-client realtime E2E (driver presence start/end, passenger presence
  "أنا هون"/"إلغاء") has been verified — see "What currently works" above.
  If you find a new issue, add it here with enough detail for the next agent
  to reproduce it, and remove the entry once fixed.

## Major architectural change: dispatch/offer/pickup-navigation removed

The product was simplified from an Uber-style nearest-driver dispatch system
to a presence-only live map, in three passes: (1) the runtime/UI removal
(dispatch service, offer/pickup endpoints, Flutter offer/pickup-nav code),
(2) a full-cleanup pass that also dropped the dead schema, (3) a migration
portability fix so the schema drop reproduces on any environment, not just
the machine it was first run on. This section (plus `docs/ARCHITECTURE.md`
for the current component map) is the sole surviving record — the earlier
retired-subsystem doc (`docs/DISPATCH.md`) has since been deleted because it
described only removed functionality.

Summary:
* **Removed at runtime**: nearest-driver ranking (OSRM matrix/`common.osrm.
  table`), `DriverOffer` creation/timeout/reconciliation, manual claim,
  accept/decline/pickup endpoints and UI, dynamic pickup navigation (backend
  `navigation` app deleted entirely), all associated realtime events.
* **Removed from the schema, via new migrations** (not by editing applied
  historical ones): the whole `dispatch` Django app and its
  `dispatch_driveroffer` table; `PassengerRequest.acknowledged_by` /
  `acknowledged_at` / `picked_up_at` / `dispatch_started_at`
  (`passengers/0004_...`, with a data migration first moving any legacy
  `ACKNOWLEDGED`/`PICKED_UP` rows to `EXPIRED`); `Driver.last_assigned_at`
  (`drivers/0005_remove_driver_last_assigned_at`). `RequestStatus` is now
  only `WAITING` / `CANCELLED` / `EXPIRED`. There is no retained-but-unused
  dispatch schema left anywhere.
* **Migration portability fix**: the table drop was first written as
  `dispatch/0002_delete_driveroffer`, applied while the `dispatch` app was
  still installed, and then the app was deleted outright. That is fine for a
  database that already applied 0002 -- but a database upgrading straight
  from an older checkout (one that never got the chance to run
  dispatch/0002 before this repository state) would be left with an orphaned
  `dispatch_driveroffer` table and no `dispatch` app left to carry a
  migration for it, since Django only consults migrations for apps in
  `INSTALLED_APPS`. `drivers/0006_drop_legacy_dispatch_driveroffer_table`
  fixes this: a hand-written `RunSQL("DROP TABLE IF EXISTS
  dispatch_driveroffer CASCADE")` in an app that is still installed, so the
  table is dropped unconditionally regardless of that database's migration
  history. Verified both ways: a fresh database (no such table ever existed)
  migrates cleanly, and a database with the table manually recreated (
  simulating a never-upgraded environment) has it dropped on `migrate`.
* All new migrations have been applied and verified on the local dev
  database; `manage.py makemigrations --check` reports no further changes.

## Uncommitted work

As of this snapshot the full presence-only cleanup (schema drop + dead-code
removal described above) is uncommitted in the working tree. Run
`git status` before assuming the working tree matches the last commit.
