# Current state

Snapshot, not history. Update this file after any substantial change instead
of appending to it forever — if a section grows stale, rewrite it, don't
accrete.

_Last updated: 2026-09-24 (web map rendering performance pass: the
outside-area mask and bubble are now drawn by `ServiceAreaLayer`, with
non-anti-aliased fills, which were the measured dominant per-frame cost on
Flutter Web; map rebuilds are isolated from dashboard UI state. See "Web
rendering" in `MAPS_AND_GEO.md`). Previous: 2026-09-23 (passenger presence lifecycle audit: WAITING
expiry is now a 5-minute heartbeat-renewed grace period, not a flat 20-minute
TTL from "أنا هون", and route/role switches now cancel an active presence
and fully stop the passenger's GPS/heartbeat immediately instead of leaving
them running in the background — see "Passenger presence heartbeat" in
`REALTIME.md`. Same-day, earlier: passenger pickup-location selection added
("أنا هون" is now GPS-seed → adjust on map → confirm; see "Passenger
pickup-location selection" in `MAPS_AND_GEO.md`)). Previous snapshot
(2026-09-19, still current otherwise): Batn al-Hawa's `service_area_width_m`
tuned 300 m → 200 m and its polygon/bounds recomputed and re-verified;
dev-GPS diagnostics strengthened after tracing a real Chrome/Edge
same-position report to stale `flutter run` processes, not a code bug; full
architecture/isolation/mobile-performance review found already-correct._

## What currently works (verified, not just implemented)

* **Map pan/zoom on Flutter Web** (2026-09-24). Measured in a release
  build under mobile emulation (DPR 3, 4× CPU), 0 markers: pan went from
  ~23 to ~32 FPS (raster ~25.5 → ~14.5 ms per frame) and zoom from ~20 to
  ~28 FPS. With 50 markers on desktop, pan went from ~73 to ~98 FPS with
  no frames over 20 ms. The cause was anti-aliased fills of the mask and
  bubble, not geometry size (78–334 points), tiles, or rebuilds.
  Bottom-card state changes no longer rebuild the map at all. The
  benchmark harness is in `frontend/tool/map_bench/`, and the rebuild
  budget is in `frontend/test/map_rebuild_budget_test.dart`.

* **Passenger WAITING presence expires on a 5-minute heartbeat grace period,
  not a flat 20-minute TTL from "أنا هون"** (2026-09-23): the passenger app
  sends a lightweight heartbeat (`POST /request/<id>/heartbeat/`) every
  ~20-30s while waiting, each one pushing `expires_at` forward by
  `PASSENGER_STALE_TIMEOUT_MINUTES` (5); `expire_due_requests` (unchanged) so
  only reclaims a row once heartbeats have genuinely stopped for a full grace
  period, however long the passenger had already been waiting — mirroring
  how driver liveness (`Driver.last_seen`) already worked. Route switching
  and the passenger→driver role switch now cancel an active waiting request
  immediately (no grace period) and fully stop the passenger's GPS watch and
  heartbeat before proceeding (`PassengerController._switchService`,
  `.leaveForOtherRole`) — previously neither cancelled the backend request
  nor stopped the underlying OS GPS stream, so a passenger could be left
  visible on an old line, or the GPS stream could keep running in the
  background, after switching away. See "Passenger presence heartbeat" in
  `docs/REALTIME.md`.
* **"أنا هون" is a two-step confirm, not one tap** (2026-09-23): pressing it
  opens pickup-location selection on the map (GPS-seeded, or the service's
  map center when GPS is denied/unavailable) instead of registering
  immediately; the passenger may tap the map or long-press-drag the marker to
  adjust the exact meeting point (validated client-side against the same
  persisted service-area polygon, `RouteConfig.containsPoint`), then presses
  "تأكيد مكان الالتقاء" to actually go WAITING with that confirmed point.
  "استخدام موقعي الحالي" resets the marker to a fresh GPS fix. The backend's
  `wait_here` was already the sole place a submitted point is validated
  (`_check_service_area`/`_check_corridor`) and stored — no backend/schema
  change was needed for this feature, only the frontend flow around the same
  endpoint. See `docs/MAPS_AND_GEO.md` "Passenger pickup-location selection".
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
* **Two independent service lines**, each one a plain `Service` row with its
  own geometry — no per-line code exists anywhere:

  | | `ramallah-khirbat-al-tira` | `ramallah-batn-al-hawa` |
  |---|---|---|
  | Arabic name | رام الله - خربة الطيرة | رام الله - بطن الهوى |
  | `route_geom` | 334 points (OSRM-built from 77 verified waypoints) | 78 points (supplied LineString, imported verbatim) |
  | `service_area_geom` | 34 streets | 24 streets |
  | `service_area_width_m` / `map_padding_m` | 200 / 250 | **200** / 150 (tuned down from the 300 default on 2026-09-19) |
  | `office_point` | 31.9054637, 35.2018951 | 31.902251, 35.203253 |
  | `area_validation_enabled` | True | **True** |
  | derived polygon | 182 pts, ~2.94 km² | **131 pts, ~1.91 km²** (was 114 pts, ~2.60 km² at the old 300 m width) |
  | bounds (sw → ne) | 31.90111/35.16889 → 31.92601/35.20746 | 31.89528/35.18051 → 31.91061/35.20674 |
  | `version` | 5 | **5** (bumped from 4 by the width change) |

  Both routes are static visual context only. The two geometries never mix:
  each line's bubble, mask, bounds, polygon validation, passengers, drivers
  and realtime partition come from its own `Service` row.
* Line selection: "اختر خط السيرفس" is shown before any map whenever more
  than one line is active, and it also chooses the direction. A passenger
  with an active "أنا هون" must cancel before switching lines; a driver on
  shift must "إنهاء السيرفس" first — and the server enforces the driver rule
  independently (`shift_active_on_other_service`, HTTP 409), so the app is
  not the only thing stopping a driver being live on two lines at once.
  Switching lines unsubscribes the old realtime partition and drops the old
  markers and static geometry before the new line loads.
* "أنا جاي" (driver is coming): a driver taps a waiting passenger and presses
  "أنا جاي"; the passenger sees "سائق جايك" and that driver's marker badged
  "جايك"; other drivers see "سائق متجه إليه" and cannot claim; the owner can
  "إلغاء التوجه". First driver wins (row locks + unique index), one passenger
  per driver, auto-cleared on passenger cancel/expiry, end-service, partition
  change, stale sweep and leaving the area. Details in `REALTIME.md`. Live
  smoke on the dev server: claim -> passenger WebSocket ~56 ms; conflict /
  non-owner cancel / release all behave as specified. **Not yet manually run
  end to end on real clients** (steps in the task hand-off).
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
* Mobile (Android) map performance: the outside-area mask, service-area
  bubble, route polyline, and office marker are built once and reused as the
  same widget instance across unrelated rebuilds (GPS ticks, realtime marker
  deltas), rather than reconstructed every build — this was the dominant
  cause of pan/zoom jank, since a fresh layer widget silently cleared
  flutter_map's own per-zoom simplification cache every time. See
  `docs/MAPS_AND_GEO.md` "Mobile performance". Covered by
  `frontend/test/map_layer_stability_test.dart`.
* Mobile startup fixes: the passenger's self-location marker is never
  rendered from the service-center fallback — only from a real, fresh GPS
  fix (`session.userLocation`, never `mapOrigin`) — and the camera
  never auto-follows GPS (first frame is framed via `initialCameraFit`;
  the first-fix recenter was removed). `PassengerController._hydrate` now
  starts the driver-fleet listener, "my request" channel, and GPS
  permission/fix concurrently instead of serially behind an unrelated REST
  call. See `docs/MAPS_AND_GEO.md` "Mobile startup". Covered by
  `frontend/test/mobile_startup_test.dart`. **Not yet manually verified on
  an Android device** — see "Known issues" below.

## Feature flags

Flags are **per service**, so a new line never inherits another line's
validation state.

| Flag | `ramallah-khirbat-al-tira` | `ramallah-batn-al-hawa` | Notes |
|---|---|---|---|
| `Service.area_validation_enabled` | **True** | **True** | enabled for Batn al-Hawa on 2026-09-19 after confirming numerically (every one of its 78 route points and 161 network points covered by its own polygon; a single valid `Polygon` at the expected extent) that its polygon corresponds to the imported 24-line network; re-confirmed after the 300→200 m width tune the same day. Gates both "أنا هون" and "ابدأ السيرفس" — see `MAPS_AND_GEO.md` |
| `Service.corridor_validation_enabled` | **False** | **False** | intentionally off; independent of the area flag |
| `Service.route_verified` | True | False | |
| `DRIVER_SELF_REGISTRATION` | False (default) | — (global) | operators provision drivers |

Check live values with `manage.py shell` — don't trust this table blindly if
it's been a while; these are meant to be flipped deliberately, so re-verify
before relying on them for a decision.

## Latest test counts

| Suite | Count | Command |
|---|---|---|
| Backend (`pytest`) | **165 passed** (actually executed, local PostGIS/Redis devstack) | as before, plus `test_pickup_location.py` (5, manual pickup-point contract) and `test_passenger_heartbeat.py` (11: `wait_here`/heartbeat grant the heartbeat-renewed grace period not a flat service TTL, long-wait-with-heartbeats never expires, no-heartbeat-for-the-grace-period expires, expired row leaves the driver snapshot, a heartbeat after expiry is rejected not resurrected, refresh/reopen reconciliation both ways, cancelled/ownership rejections). |
| Flutter (`flutter test`) | **175 passed**, `flutter analyze`: 0 issues | as before, plus `map_rebuild_budget_test.dart` (2: exact map rebuild counts in both dashboards), plus `pickup_location_test.dart` (10), `pickup_marker_interaction_test.dart` (3, map gesture wiring) and `passenger_presence_lifecycle_test.dart` (10: confirm stops GPS, heartbeat starts/stops correctly around confirm/cancel/expiry-via-rejected-heartbeat, route switch and role switch cancel immediately and stop GPS/heartbeat, a restored-on-refresh request resumes its heartbeat, repeated switching creates no duplicate timers). |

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
* The mobile startup fixes (fake self-location marker, one-time
  auto-center, `_hydrate` concurrency) above are covered by unit/widget
  tests but have **not yet been manually verified on an Android emulator or
  physical device** — the "first ~7 seconds of pan jank" report that
  motivated the concurrency fix was diagnosed by code inspection
  (`[MAP-STARTUP]`/`[GPS-STARTUP]` timing logs), not by on-device profiling.
  Confirm with the manual test steps in `docs/MAPS_AND_GEO.md` "Mobile
  startup" before considering this closed.
* `ramallah-batn-al-hawa`'s `service_area_width_m` was tuned from the 300 m
  field default down to 200 m on 2026-09-19 (data change only — no source
  LineStrings touched, no migration). Numerically re-confirmed at the new
  width: single valid `Polygon`, 131 outer-ring points, ~1.91 km² (down from
  114 pts / ~2.60 km² at 300 m), all 78 route points and 161 network points
  still covered, office point still covered, `version` bumped 4→5. **Still
  not yet visually confirmed in the app** — the numeric check proves the
  polygon is geometrically correct for the supplied network at this width,
  not that 200 m reads well on screen. If it still looks off once viewed,
  tune again for this service only (never Tira's) and re-verify the same way.
* The two-line flows (selection screen, switching lines, passenger blocked
  while waiting, driver blocked while on shift) are covered by automated
  tests but have **not yet been manually verified end-to-end** with two
  clients on two different lines.
* Mobile map smoothness was re-inspected against `osm_map_view.dart`
  specifically (polygon/mask repaint, polyline rendering, marker rebuilds,
  dashboard-driven rebuilds, first-snapshot batching) with no new code
  change: static layer caching, marker widget caching, and one-emit-per-
  snapshot batching (`SnapshotDeltaSync._resync`) already cover every one of
  those areas. No further evidence-based optimization was found; the
  on-device Android verification note above still stands.
* **Chrome/Edge dev-GPS "both drivers at the same position" traced and
  fixed (2026-09-19).** The override mechanism itself was proven correct end
  to end — a `flutter build web --debug` compiled twice with different
  `DEV_DRIVER_LAT/LNG` embeds each build's own coordinate and no other
  (verified by grepping the compiled `main.dart.js`) — and the real
  `Driver.location` history in the dev DB showed the actual cause: two test
  driver accounts (`driver1`/`driver2`) each carry both documented Tira
  override coordinates at different past times, then converge on the exact
  same non-override coordinate seconds apart, the signature of real
  browser/OS geolocation (identical on one physical machine) taking over
  because the dev override was not actually active in one or both sessions
  — almost certainly a `flutter run` process that was hot-reloaded/restarted
  with new `--dart-define` values instead of fully stopped and relaunched
  (dart-defines are fixed at initial compile and cannot change via `r`/`R`).
  No code bug existed; the fix is stronger, unmissable diagnostics: a fixed-
  shape `[DEV-GPS] ACTIVE lat=... lng=...` / `[DEV-GPS] INACTIVE (real GPS)`
  line at resolution, and a `[DEV-GPS] POST driver/location lat=... lng=...`
  line at the start-service call (previously only the background/heartbeat
  write had one) — see `DEV_TESTING.md`. Two fresh `flutter run` processes
  with the documented commands have not yet been re-run manually to confirm
  the diagnostics surface a real mismatch immediately; do that before
  considering this fully closed.
* **Android map tile-loading pass (2026-09-19), code-evidence only —
  nothing measured on a physical device (only an x86 emulator was
  attached).** Changed: Impeller opt-out removed from `AndroidManifest.xml`;
  tile URL → `tile.openstreetmap.org` (was the `.de` mirror + `.fr`
  fallback); `abortObsoleteRequests` back to default true (was false);
  `panBuffer` 2→1, `keepBuffer` 4→default 2; explicit `retinaMode: false`;
  mask ring shrunk from ±85° to bounds ±1°; redundant nested
  `RepaintBoundary` removed. flutter_map is 8.3.2, so built-in persistent
  tile caching is active (default provider, not overridden). Profile APK
  builds; analyze/tests pass. **Still to do on a physical phone** (`flutter
  run --profile -d <id>` + DevTools): confirm Impeller renders the mask/route
  correctly, compare `panBuffer` 1 vs 0, and check cold vs cached tile
  latency — if tile responses stay slow while frame times are good, tile
  network latency is the limit and the next step is a production tile
  provider or self-hosted tiles (not done here).
* **Live-marker scalability reviewed (2026-09-19)**: one update rebuilds only
  the marker layer; bursts coalesce into one build; see `MAPS_AND_GEO.md`
  "Live-marker scalability" for measured numbers and what was deliberately
  not added. **Not yet measured on a physical Android device** -- use the
  `DEV_SYNTHETIC_MARKERS` profile run described there.
* **Explicit-action latency (2026-09-19)**: publish path measured fast
  (start ~12-14 ms, end ~8-11 ms server-side); the 1-2 s came from a cold
  service-polygon computation (5-6 s, lazily cached -- now a persisted artifact, see `MAPS_AND_GEO.md`), a fresh GPS
  fix per tap, and end-service awaiting a report POST first -- all fixed, see
  `REALTIME.md`. **Not yet measured on a physical phone**: run both apps with
  `DEV_LATENCY_LOGS=true` (see `DEV_TESTING.md`) to split GPS / network /
  WebSocket / render on real hardware and Wi-Fi.
* A full architecture/algorithm review (generic multi-service structure,
  service isolation, service-switch cleanup, realtime keyed-store algorithm,
  mobile rendering pipeline) found the existing implementation already
  correct against every item checked — see `MAPS_AND_GEO.md` and
  `ARCHITECTURE.md`, both updated where a claim needed re-verifying rather
  than just re-asserting. One stale comment (`services/models.py` referring
  to `route_geom` as if only the Tira line used it) was corrected; no other
  dead code, duplicate state, or stale single-service assumption was found.
* No other outstanding known functional bugs at time of writing. Live manual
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

## Adding another line

No code change is required, and none should be written. Drop the line's two
GeoJSON files into `backend/services/route_data/`, add an entry to
`route_data/services.json`, then:

```
manage.py seed_services --service <slug>
manage.py import_route_geojson --service <slug> --file <...route.geojson>
manage.py import_service_area_geojson --service <slug> --file <...service_area.geojson> --office-from-point
```

The line then appears in `GET /api/v1/services/`, in Django Admin, and in
the app's selection screen by itself (the import commands leave its polygon generated and ready). Leave `area_validation_enabled` False
until its own bubble has been confirmed visually.

## Uncommitted work

As of this snapshot the presence-only cleanup (schema drop + dead-code
removal described above) and the multi-service work are uncommitted in the
working tree. Run `git status` before assuming the working tree matches the
last commit.
