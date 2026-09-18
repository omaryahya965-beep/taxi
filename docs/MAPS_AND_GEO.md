# Maps and geometry

Owns: the service route (visual context only), the service-area polygon, and
how both maps are framed and masked. Read this before touching
`backend/services/geometry.py`, `backend/services/models.py` (geometry
fields), or `frontend/lib/services/map/`. There is no dynamic pickup
navigation in this product — see `docs/DISPATCH.md`.

## Two independent input geometries (never mix these)

| Field | What it is | Required |
|---|---|---|
| `Service.route_geom` | PRIMARY centerline: the single driving line, built from ordered mandatory waypoints via OSRM (`services/routing.py`, `services/management/commands/build_route_osrm.py`) | yes, for a usable route |
| `Service.service_area_geom` | Optional `MultiLineString`: the broader traced network of covered streets around the route (imported via `import_service_area_geojson` or pasted in the admin) | no |
| `Service.office_point` | Static reference landmark (e.g. dispatch office); shown identically on both apps, never affects bounds/version/validation | no |

**The service-area polygon** — used for the blue map bubble, the outside-area
mask, camera framing, and `outside_service_area` validation — is computed in
exactly one place: `services/geometry.py::_compute` /
`map_geometry` / `service_area_polygon`. It's `ST_Buffer` (smooth,
`quad_segs=8`) of the union of whichever of `route_geom` / `service_area_geom`
are set, by `service_area_width_m`; `map_padding_m` adds camera breathing
room on top. Falls back to a circle around `Service.center` only if neither
geometry exists yet.

`covers_point(service, point)` is the one function that answers "is this
point inside the service area" — used identically for driver eligibility
(`dispatch/candidates.py`), passenger validation (`passengers/lifecycle.py::_check_service_area`),
and marker-visibility gating (`passengers/lifecycle.py::_broadcast_waiting_location`).
Never write a second polygon-membership check.

Cached in Redis keyed by `f"...:{service.pk}:{service.version}"` —
`Service.save()` auto-bumps `version` whenever a field in `VERSIONED_FIELDS`
changes, which invalidates the cache and the Flutter-side `RouteConfig` cache
together.

## Validation flags (independent, both default False)

| Flag | Checked in | Effect when True |
|---|---|---|
| `corridor_validation_enabled` | `passengers/lifecycle.py::_check_corridor` | rejects "أنا هون" further than `corridor_width_m` from `route_geom` (centerline distance) |
| `area_validation_enabled` | `passengers/lifecycle.py::_check_service_area` | rejects "أنا هون" outside the service-area polygon (`outside_service_area`, 422) |

Both require the route to already be `route_verified` (corridor) or are
independent of it (area). Neither should be flipped except by deliberate
human action after visually confirming the geometry — see `CURRENT_STATE.md`
for current values.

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

* **Outside-area mask**: one `fm.Polygon` whose outer ring is a world-covering
  rectangle and whose `holePointsList` is the service-area shape(s) — the
  tiles inside the hole are untouched; only the outside is tinted. Never
  crops or re-renders tile data.
* **Camera framing**: `RouteConfig.bounds` (server-computed area + padding)
  drives the initial `fitBounds` on `onMapReady`, identically for passenger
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

## No pickup navigation

Navigation is not a feature of this product. There is no dynamic driver→
passenger routing, no ETA calculation, and no rerouting — the fixed service
route (`Service.route_geom`) is shown only as static visual map context. See
`docs/DISPATCH.md` for the pickup-navigation subsystem that was removed.

## Driver GPS override (dev-only — see `DEV_TESTING.md` for full detail)

`frontend/lib/services/dev/dev_location_override.dart` — a compile-time,
`kDebugMode`-gated `LocationService` replacement selected by
`--dart-define=DEV_DRIVER_LAT/LNG`. It replaces the location source *before*
the map marker, shift-start location, GPS watch, heartbeat/API write, and
therefore before dispatch/OSRM ever see a coordinate — there is exactly one
GPS source in the app (`locationServiceProvider`), and the override replaces
that source rather than patching any downstream consumer. Never key this by
authenticated account — a previous attempt at that depended on auth-state
timing and provider rebuild order, which was fragile; the dart-define
approach has no such dependency.

## Tests

`backend/tests/test_service_area.py`, `test_spatial.py`,
`frontend/test/route_config_service_area_test.dart`,
`frontend/test/map_and_privacy_test.dart` (mask/camera-constraint cases),
`frontend/test/dev/dev_location_override_test.dart`.
