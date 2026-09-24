# Maps and geometry

Owns: the service route (visual context only), the service-area polygon, and
how both maps are framed and masked. Read this before touching
`backend/services/geometry.py`, `backend/services/models.py` (geometry
fields), or `frontend/lib/services/map/`. There is no dynamic pickup
navigation in this product.

## Every line owns its own geometry

There is more than one service line, and each is a plain `Service` row: its
own `route_geom`, `service_area_geom`, `office_point`, widths, bounds and
validation flags. Nothing below is global — the polygon, bubble, mask,
camera bounds and `covers_point` check always take a `Service` argument and
always the **selected** one (`frontend/lib/providers/service_provider.dart`).

Consequences worth stating explicitly, because breaking them is easy and
silent:

* Never merge or compare two services' geometry, and never reuse one line's
  coordinates, width, or bounds as a default for another. A width that
  frames one line's streets well will be wrong for a line whose streets sit
  differently; start from the field default and tune per service.
* Adding a line is data only: two GeoJSON files under
  `backend/services/route_data/`, an entry in `route_data/services.json`,
  and the generic `seed_services` / `import_route_geojson` /
  `import_service_area_geojson` commands (`--service <slug|id>`;
  `--office-from-point` takes the office from the single `Point` feature in
  the service-area file). No per-line command, model, class or branch.
* The imported geometry is authoritative and is stored exactly as supplied.
  Simplification is a **display** concern only (flutter_map's per-zoom
  simplification of the route polyline, plus a 2000-point safety cap in
  `_forDisplay()` that no real line comes near); it never rewrites what the
  backend serves or validates against.

## Two independent input geometries (never mix these)

| Field | What it is | Required |
|---|---|---|
| `Service.route_geom` | PRIMARY centerline: the single driving line, built from ordered mandatory waypoints via OSRM (`services/routing.py`, `services/management/commands/build_route_osrm.py`) | yes, for a usable route |
| `Service.service_area_geom` | Optional `MultiLineString`: the broader traced network of covered streets around the route (imported via `import_service_area_geojson` or pasted in the admin) | no |
| `Service.office_point` | Static reference landmark (e.g. dispatch office); shown identically on both apps, never affects bounds/version/validation | no |

**The service-area polygon** — used for the blue map bubble, the outside-area
mask, camera framing, and `outside_service_area` validation — is computed in
exactly one place: `services/geometry.py::_compute` (via `regenerate`) and
read through `map_geometry` / `service_area_polygon`. It's `ST_Buffer` (smooth,
`quad_segs=8`) of the union of whichever of `route_geom` / `service_area_geom`
are set, by `service_area_width_m`; `map_padding_m` adds camera breathing
room on top. Falls back to a circle around `Service.center` only if neither
geometry exists yet.

`covers_point(service, point)` is the one function that answers "is this
point inside the service area" — used identically for driver visibility
(`drivers/models.py::DriverQuerySet.visible`), passenger validation
(`passengers/lifecycle.py::_check_service_area`), and marker-visibility
gating (`passengers/lifecycle.py::_broadcast_waiting_location`). Never write
a second polygon-membership check.

**The polygon is a persisted, precomputed artifact.** Building it (PostGIS
buffer/union) takes 5-6 s for the real lines, so it is generated only when its
inputs change -- `Service.save()` regenerates it when `route_geom`,
`service_area_geom`, `service_area_width_m`, `map_padding_m` or `center` change
(detected by a fingerprint, `area_inputs_hash`; unrelated metadata edits do
not rebuild) -- and stored on the row: `area_polygon` (the generated
Polygon, the exact one served to apps and used by `covers_point`),
`map_derived` (bounds/center) and `area_inputs_hash`. The source geometries
are never overwritten. Every operator path (import commands, admin, the staff
PUT endpoints) goes through `save()`, so the polygon is ready when they finish
(the PUTs and admin saves therefore take seconds -- by design, not a live
request). Runtime only reads the stored geometry: a Redis flush, a server or
worker restart, or any cache miss cannot cause a rebuild, and there is no
warm-up job. A service whose geometry was never generated (or bypassed `save()`
via `.update()`) is *not ready*: readers raise `service_geometry_not_ready`
(HTTP 503) rather than silently building inside a request. Fix/verify with
`manage.py regenerate_service_geometry [--service X] [--force] [--check]`
(`--check` exits non-zero on stale/not-ready services; bump
`geometry.ALGORITHM_VERSION` when the generation rules change).
`Service.version` still bumps on `VERSIONED_FIELDS` changes and invalidates the
Flutter-side `RouteConfig` cache.

## Validation flags (independent, both default False)

| Flag | Checked in | Effect when True |
|---|---|---|
| `corridor_validation_enabled` | `passengers/lifecycle.py::_check_corridor` | rejects "أنا هون" further than `corridor_width_m` from `route_geom` (centerline distance) |
| `area_validation_enabled` | `passengers/lifecycle.py::_check_service_area` (passenger) and `drivers/shift.py::start_service` (driver) | rejects "أنا هون" / "ابدأ السيرفس" outside that service's own polygon (`outside_service_area`, 422) |

Both require the route to already be `route_verified` (corridor) or are
independent of it (area). Neither should be flipped except by deliberate
human action after visually confirming the geometry — see `CURRENT_STATE.md`
for current values.

`area_validation_enabled` is a **hard, symmetric gate on both sides of the
map** once flipped: a passenger outside the polygon can't create a WAITING
presence, and a driver outside it can't start a shift — both fail with the
same error before any row is written or any event published. This is
distinct from, and layered on top of, an **unconditional** geographic filter
that already exists independently of the flag: `Driver.objects.visible()`
(`drivers/models.py`) always excludes an out-of-polygon driver from the REST
fleet snapshot, and `drivers/shift.py::publish_driver_updated` always
substitutes `driver_removed` (reason `outside_area`) for `driver_updated`
once an already-started driver drifts outside — so a driver who was inside
when their shift began and later leaves stops being operationally visible
immediately, without waiting for the normal stale-driver timeout, regardless
of whether the flag is set. The flag only controls whether *starting* a
shift or presence outside the polygon is refused outright versus silently
invisible.

## Passenger pickup-location selection

"أنا هون" is two steps, not one: pressing it seeds a movable marker from GPS
(or the service's own map center when GPS is denied/unavailable) via
`PassengerController.beginPickupSelection` (`frontend/lib/providers/
passenger_provider.dart`), and only "تأكيد مكان الالتقاء"
(`PassengerController.confirmPickup`) actually calls `wait_here` — with the
**confirmed marker position**, which may differ from the raw GPS fix. Moving
the marker (tap-to-place via `OsmLiveMapView`'s `onMapTap`, or long-press-
then-drag on the marker itself, `MapMarkerKind.pickupSelection`) never
touches `wait_here` directly; it only updates local state
(`PickupSelection.selected`) through `updatePickupSelection`, which is
rejected client-side (marker stays put, `PickupSelection.outOfRange`) when
the point falls outside `RouteConfig.containsPoint` — a point-in-polygon test
against `serviceAreaShapes`, i.e. the *same* persisted polygon this file's
"one geometry source of truth" note describes, just read on the client
instead of computed. This is a UX nicety only: `wait_here` independently
re-validates the confirmed point server-side exactly as it always has (`_check_service_area`/`_check_corridor` above), so a stale client polygon or a
tampered request is still rejected with `outside_service_area`/
`outside_corridor` regardless of what the client accepted. The GPS stream
keeps running during selection (so "استخدام موقعي الحالي" /
`resetPickupToGps` can reuse a fresh fix and the live GPS dot, `user`
marker, stays visible and distinct from the pickup marker) but a background
GPS tick never overwrites an in-progress manual selection — only an explicit
tap/drag/reset does. See `backend/tests/test_pickup_location.py` and
`frontend/test/pickup_location_test.dart` /
`frontend/test/pickup_marker_interaction_test.dart`.

Marker drag uses a **long press**, not a plain touch-drag: the marker sits
inside the same widget flutter_map uses for its own pan/zoom gesture
recognition, so a bare pan gesture on it competes with (and reliably loses
to) the map's own pan recognizer in the same gesture arena. A long press
wins that arena instead — see the comment on `OsmLiveMapView`'s draggable
marker branch.

## Route geometry pipeline (operator workflow, not runtime)

1. `services/route_data/*.waypoints.json` — ordered mandatory waypoints.
2. `manage.py build_route_osrm --service <slug> --waypoints <file> --save` —
   calls OSRM, saves `route_geom` via `Service.set_route()` (always resets
   `route_verified=False` and `corridor_validation_enabled=False`).
3. Visual check against `route_previews/<slug>.geojson`.
4. `manage.py verify_route --service <slug>` (add `--enable-corridor` only
   once satisfied) sets `route_verified=True`.
5. Service-area network imported separately via
   `import_service_area_geojson` — never touches `route_verified`/corridor.

## Flutter map rendering (`frontend/lib/services/map/osm_map_view.dart`)

Layer order, bottom to top: OSM tiles → **outside-area mask** → service-area
polygon (light-blue bubble) → service route polyline (static visual context
only) → office landmark marker → operational markers.

* **Outside-area mask + bubble**: one `ServiceAreaLayer`
  (`frontend/lib/services/map/service_area_layer.dart`) draws the mask (an
  outer ring well past the service bounds, ±1°, with the service-area
  shape(s) cut out, even-odd), then the light-blue bubble fill, then its
  1.4 px border. Tiles inside the hole are untouched; only the outside is
  tinted. It never crops or re-renders tile data. The fills are drawn
  without anti-aliasing for speed on Flutter Web; see "Web rendering" below.
* **Camera framing**: `RouteConfig.bounds` (server-computed area + padding)
  drives the initial framing (`initialCameraFit`, so the first frame is already framed), identically for passenger
  and driver. Never fit to GPS alone on initial load.
* **Pan constraint**: `fm.CameraConstraint.containCenter(bounds: ...)` on the
  same bounds — soft (viewport edges may still show a little beyond it), so
  the map never wanders far from the service area.
* `RouteConfig.serviceAreaShapes` is `List<List<LatLngPoint>>` because the
  backend can legitimately return a `MultiPolygon` (disjoint traced streets)
  — one `fm.Polygon` per shape.
* Nothing here is hardcoded: refining the real route or service-area network
  later is a backend-only change (admin, management commands, or
  `PUT /services/{id}/service-area/`), never a Flutter change.

## Mobile performance (Android first)

The dominant cost behind pan/zoom jank was never the polygon/mask geometry
itself — it was rebuilding the layer *widgets* on every unrelated
`OsmLiveMapView` rebuild (a GPS tick, a realtime marker delta, a parent
`Consumer` re-running because some unrelated dashboard state changed).
flutter_map already re-simplifies `Polygon`/`Polyline` points per zoom level
and caches the result (`simplificationTolerance`, keyed by `zoom.floor()`),
but that cache lives in the layer's `State` and is cleared in
`didUpdateWidget` — which fires whenever a *new* layer widget instance
replaces the old one, even one with identical content. Constructing a fresh
`fm.PolygonLayer(...)`/`fm.PolylineLayer(...)` inline on every build (as
this file used to) therefore silently defeated that cache on every
unrelated rebuild, forcing full re-projection/re-simplification of the
service-area/mask/route points far more often than necessary.

The fix, entirely inside `OsmLiveMapView`'s `State`:

* The mask + bubble (`ServiceAreaLayer`), service-route polyline, and
  office-landmark marker are each built **once**, in `_refreshServiceLayers`,
  and cached as `Widget` fields (`_serviceAreaLayer`,
  `_servicePolylineLayer`, `_officeMarkerLayer`) — rebuilt only when
  `RouteConfig` identity actually changes, never on a GPS tick or a realtime
  marker delta. `build()` reuses the exact same widget instances every other
  time, so Flutter's element diffing short-circuits (`oldWidget == newWidget`
  is trivially true for an identical object) and flutter_map's own
  simplification cache survives. Switching lines changes the `RouteConfig`
  identity, so the cached layers are rebuilt from the new line's geometry —
  the caching is per line and never leaks the previous one's bubble, mask,
  route or office marker onto the new map.
* `TileLayer` and its `NetworkTileProvider` are likewise built once
  (`late final` fields) instead of constructed fresh per build, so the tile
  provider (and its one long-lived HTTP client) is never silently churned;
  flutter_map (8.3.2) disposes it with the layer.
* **Tile loading settings** (all in `OsmLiveMapView`): official OSM URL
  `https://tile.openstreetmap.org/{z}/{x}/{y}.png` (no mirror, no
  `fallbackUrl`, which bypasses caching); `retinaMode: false` (emulated
  retina would request four tiles per tile); `panBuffer: 1` and default
  `keepBuffer`; default `NetworkTileProvider` so the built-in persistent
  on-disk cache (HTTP-header-driven) and `abortObsoleteRequests` (tiles
  abandoned by fast pan/zoom stop downloading) stay ON — both were previously
  disabled/oversized (`abortObsoleteRequests: false`, `panBuffer: 2`,
  `keepBuffer: 4`). No bulk prefetch: OSM policy forbids it.
* **Renderer**: the explicit `EnableImpeller=false` manifest opt-out (present
  since the initial commit, undocumented, no recorded bug) was removed;
  Android uses Flutter's default renderer.
* **Outside mask ring** is the service bounds ±1° (not ±85° world): same
  look, but coordinates stay small instead of ~1e8 px at high zoom.
  Display-only.
* `_forDisplay()` is only a 2000-point safety cap (uniform stride
  decimation above it). The real lines are drawn exactly as served (route
  78 / 334 points, area 131 / 160). The old 120/200 cap halved the area
  outline for no measurable gain: per-frame cost follows the pixels a shape
  covers, not its vertex count. This is **display-only**: it never touches
  `Service.route_geom` / `service_area_geom`, PostGIS eligibility
  filtering, or backend validation.
* Markers are unaffected by any of this — the marker layer is deliberately
  still rebuilt on every relevant change (that's the whole point of a live
  map), but `_mapMarkers()` already skips rebuilding the marker list itself
  when neither the marker set nor the clustering zoom step changed.

Regression guard: `frontend/test/map_layer_stability_test.dart` asserts the
`ServiceAreaLayer` widget instance is `identical()` across two
builds that share the same `RouteConfig` but differ in markers (simulating a
realtime delta, and separately an initial multi-marker snapshot) — if a
future change reconstructs these layers per-build again, this test fails.

## Web rendering (Flutter Web / CanvasKit)

Production is a `flutter build web --release` (dart2js + CanvasKit, no
`--wasm`; see `frontend/vercel.json`). On the web, every frame
re-rasterises the whole scene: there is no raster cache and no partial
repaint. So a single marker update costs a full frame, tiles and overlays
included. What matters is (a) how expensive one frame is and (b) not
producing frames or map widget work nobody asked for.

**Measured bottleneck (2026-09-24).** Release build, headless Chrome on the
real GPU, mobile emulation (390×844, DPR 3, 4× CPU throttle), real
production geometry, 0 markers. Removing layers one at a time:

| Variant | Pan FPS | Raster ms |
|---|---|---|
| Baseline | ~23 | ~25.5 |
| No mask | ~30 | ~16.7 |
| No bubble | ~28.5 | ~18.5 |
| No geometry at all | ~56 | ~3.7 |
| Tiles blocked | unchanged | unchanged |

A tighter mask ring (±0.05°) changed nothing, and neither did
`useAltRendering` (earcut per frame moved the cost into build). The cost is
CanvasKit (no MSAA) rasterising an **anti-aliased** fill of a large concave
path into a CPU coverage mask every frame, at full device resolution.
`PolygonLayer` cannot turn anti-aliasing off, so `ServiceAreaLayer` draws
the two fills with `isAntiAlias = false` (GPU stencil-and-cover) and keeps
the anti-aliased border stroke on top. The border sits exactly on the fill
edges, so screenshots before and after differ only by a sub-pixel border
shift. The same layer with anti-aliased fills was as slow as baseline, which
confirms that anti-aliasing, not the layer, was the cost. Result:

| | Pan FPS | Raster ms | Zoom FPS |
|---|---|---|---|
| Before | ~23 | ~25.5 | ~20 |
| After | ~32 | ~14.5 | ~28 |

The remaining raster cost is mostly the anti-aliased route polyline and the
bubble border (~3 ms each, throttled). They stay anti-aliased on purpose:
aliasing on a 5 px line is visible at DPR 1.

**Rebuild isolation.**
* `OsmLiveMapView` caches its `MapOptions`, per route and tap mode, with
  method tear-offs for the callbacks. flutter_map compares those callbacks
  and `initialCameraFit` by identity, so the options used to look changed
  on every build.
* It also caches the `MarkerLayer` and the whole `FlutterMap` subtree,
  reusing them whenever the options and the built marker list are
  unchanged.
* Both dashboards build their map `Consumer` once (`late final _mapLayer`),
  so header and bottom-card state never reaches the map.

Guarded exactly (framework rebuild hook, not timings) by
`frontend/test/map_rebuild_budget_test.dart`, against the real dashboards:

* 10 s idle: 0 map rebuilds.
* A GPS tick or one realtime delta: 1 `OsmLiveMapView`, 1 `FlutterMap`,
  1 `MarkerLayer`; tile, route and area layers 0.
* A bottom-card-only change: 0 map rebuilds (it was 2 map + 2 marker
  layers).

**Benchmark harness** (not part of the app):
`frontend/tool/map_bench/main.dart`, a separate entrypoint rendering the
production `OsmLiveMapView` with a saved `GET /api/v1/services/<id>/`
response and N synthetic markers through scripted phases
(`idle|pan|zoom|one|burst`). It is driven over CDP by
`frontend/tool/map_bench/run_bench.mjs`, which adds tile request counts
and CPU time per phase. See the header of either file for usage. Numbers
move ±15% run to run on a desktop machine, so repeat a variant before
trusting a difference.

## Live-marker scalability

One `driver_updated` / `passenger_updated` (already a keyed-store entry
replace, `keyed_realtime_store.dart`) costs: repository `emit()` (O(N) list
copy) -> controller `state` -> the marker provider recomputes the marker list
(O(N), value-equal `MarkerList`) -> only the map's own `Consumer` rebuilds ->
`OsmLiveMapView._mapMarkers` reuses the cached `fm.Marker` for every unchanged
marker -> `MarkerLayer` relays out its children. Tile layer, mask, bubble,
route, office marker, camera and the rest of the dashboard are untouched
(asserted in `frontend/test/marker_scalability_test.dart`). A burst arriving
within one frame collapses into one map rebuild, newest value per id wins,
nothing accumulates (100 updates on 250 markers: ~2-5 ms to apply, one
build).

Measured (desktop test VM, Dart/widget CPU only -- **not** the phone's raster
thread or tiles): store+provider < 1 ms even at 500 markers; the cost that
grows is the `MarkerLayer` pass over markers actually built. At overview
zoom, clustering (>= 11 markers, zoom < 16.5) and flutter_map's own
off-screen culling (`pixelBounds.overlaps`) keep 500 markers at ~7-14 ms per
update. Worst case -- street zoom, every marker inside the viewport, so
nothing is clustered or culled -- per update: 50 markers ~12 ms, 100 ~15 ms,
250 ~26-37 ms, 500 ~50-65 ms (`DENSE` lines in that test). Experiments that
did **not** help and were reverted: a `RepaintBoundary` per marker, and
removing marker shadows (no CPU change; shadow raster cost is GPU-side and
unmeasurable here). So no viewport culling, extra clustering, coalescing or
`CustomPainter` marker layer was added; revisit only if on-device profiling
shows in-view marker counts in the hundreds are real.

On-device measurement (debug/profile only, inert without the define, never in
release): `flutter run --profile -d <id> --dart-define=DEV_SYNTHETIC_MARKERS=250`
plus optional `--dart-define=DEV_SYNTHETIC_MODE=idle|one|burst50|burst100`
(`lib/services/dev/synthetic_markers.dart`).

## Mobile startup (fake location + first-seconds jank)

Two related Android startup bugs and their fixes:

**1. A fake self-location marker at the service center, jumping to the real
GPS position a few seconds later.** The passenger's `mapOrigin` getter
(`frontend/lib/providers/passenger_provider.dart`) deliberately falls back to
`RouteConfig.center` when no GPS fix is known yet — that fallback exists
*only* for camera framing and the "nearby drivers" radius filter, both of
which need *some* reference point even before GPS resolves. The bug was
`passengerMarkersProvider` (`frontend/lib/providers/map_provider.dart`) using
that same `mapOrigin` to place the rendered "this is you" marker, so it
appeared at the service center immediately (a real place, but never where
the passenger actually is) and then jumped once a real fix arrived. Fixed by
having the marker read `session.userLocation` directly — which is `null`
until `LocationService` has actually produced a fix (a fresh
`getCurrent()`/`watch()` result, gated by the existing 2-minute
last-known-position freshness rule) — so **no self marker is ever rendered
before a real, fresh GPS fix exists**. The idle-state bottom card also shows
"جاري تحديد موقعك..." while permission is granted but no fix has arrived yet,
so the passenger isn't left wondering why nothing is happening.

**2. One camera action at startup, and no auto-follow of GPS.** The map's
first frame is already framed on the service-area bounds (`MapOptions.
initialCameraFit`, route + bubble + padding). If bounds arrive later (cache
miss), or the service version changes, `didUpdateWidget` fits once. The
first GPS fix only shows the self marker: it never moves the camera. A
former "center once on first fix at zoom 18" jump was removed -- it was an
extra camera move during startup (jank) and landed on a zoom where the
service bubble filled the screen. Centering on the user is now only the
explicit recenter button. Framing was also previously a *second* move
(centre/zoom guess, then `fitCamera` in `onMapReady`), which flashed an
unstable first view; `onMapReady` now fits only if bounds were unknown at
creation.

**First-seconds jank.** Code inspection (see the temporary `[MAP-STARTUP]` /
`[GPS-STARTUP]` `devLog` timestamps added at `OsmLiveMapView.initState`,
`onMapReady`, and each stage of `PassengerController._hydrate`/
`_ensureGpsWatch`) found `_hydrate` was serialized: it awaited the
`activeFor` REST call (an unrelated "restore my active request" check)
*before* starting the driver-fleet listener, the "my request" realtime
channel, or the GPS permission check/first fix. The map surface itself was
never blocked by this (it renders from the first frame regardless of
`_hydrate`), but real data — the first driver markers and the first GPS fix —
was needlessly delayed behind one REST round-trip. Fixed by starting all
three independent startup tasks concurrently; `activeFor`'s result (used
only to restore direction/`myRequest`) is applied when it resolves, and the
driver/my-request listeners are only restarted if that reveals a different
direction than the one they were started with. Static geometry, tile
loading, and marker-list caching are unaffected by any of this (see "Mobile
performance" above) — a multi-marker initial snapshot renders in one update
and does not disturb the static layers either (see the second case in
`map_layer_stability_test.dart`).

The `[MAP-STARTUP]`/`[GPS-STARTUP]` logs are debug-only (`devLog`, compiled
out of release) and fire once per screen open, not per frame — left in
deliberately as low-noise diagnostics, following the existing `[DEV-GPS]`
precedent.

Regression guard: `frontend/test/mobile_startup_test.dart`.

## No pickup navigation

Navigation is not a feature of this product. There is no dynamic driver→
passenger routing, no ETA calculation, and no rerouting — the fixed service
route (`Service.route_geom`) is shown only as static visual map context. An
earlier pickup-navigation subsystem was fully removed (see
`docs/CURRENT_STATE.md` "Major architectural change").

## Driver GPS override (dev-only — see `DEV_TESTING.md` for full detail)

`frontend/lib/services/dev/dev_location_override.dart` — a compile-time,
`kDebugMode`-gated `LocationService` replacement selected by
`--dart-define=DEV_DRIVER_LAT/LNG`. It replaces the location source *before*
the map marker, shift-start location, GPS watch, and heartbeat/API write —
there is exactly one GPS source in the app (`locationServiceProvider`), and the override replaces
that source rather than patching any downstream consumer. Never key this by
authenticated account — a previous attempt at that depended on auth-state
timing and provider rebuild order, which was fragile; the dart-define
approach has no such dependency.

`locationServiceProvider` is a plain (non-family) `Provider`: its value is
resolved once per process and never re-evaluated, so once a session resolves
to the override there is no code path that can later swap in real
geolocation for that session — "one effective location source" holds by
construction, not by convention. If the defines are absent or unparsable,
the override is simply never selected and the real `LocationService` is
returned untouched; there is no fake/default coordinate anywhere in that
fallback path. `[DEV-GPS] ACTIVE lat=... lng=...` /
`[DEV-GPS] INACTIVE (real GPS)` prints once at resolution, and
`[DEV-GPS] POST driver/location lat=... lng=...` prints on every write
(start-service and the throttled heartbeat/tracking write alike), so which
source is live is never something that has to be inferred from where a
marker happens to land — see `DEV_TESTING.md` for the failure mode this
catches (a `flutter run` session that never actually got the dart-define, so
real browser geolocation silently took over instead).

## Tests

`backend/tests/test_service_area.py`, `test_spatial.py`,
`frontend/test/route_config_service_area_test.dart`,
`frontend/test/map_and_privacy_test.dart` (mask/camera-constraint cases),
`frontend/test/map_layer_stability_test.dart` (static layer widgets survive
unrelated rebuilds and a multi-marker initial snapshot -- the mobile
pan/zoom performance guard), `frontend/test/map_rebuild_budget_test.dart`
(exact map rebuild counts in the real dashboards: idle, GPS tick, realtime
delta, UI-only change), `frontend/test/mobile_startup_test.dart` (no
fake self-location marker),
`frontend/test/dev/dev_location_override_test.dart`.
