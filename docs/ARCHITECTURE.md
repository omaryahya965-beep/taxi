# Architecture

High-level component map and the presence lifecycle. For subsystem detail see
`MAPS_AND_GEO.md`, `REALTIME.md`. For setup/running see `backend/README.md`
and the root `README.md`. For what was removed and why, see `CURRENT_STATE.md`
"Major architectural change".

## What this is

A real-time driver–passenger presence map, not a ride-dispatch system:

* Passenger presses "أنا هون" → becomes visible to drivers on the map.
* Driver presses "ابدأ السيرفس" → sees every active passenger in their
  partition (same service, same direction, inside the service area).

There is no driver assignment, no offer/claim, and no pickup navigation.

The product runs **several independent service lines**, and a line is data,
not code: one `Service` row with its own geometry and config. Everything
service-scoped — map geometry, area validation, REST snapshots, realtime
partitions, "أنا هون", and the driver shift — is keyed by `service_id`
(plus `direction`), so two lines never see each other. A third line needs a
row and its GeoJSON, not a code change. See `docs/MAPS_AND_GEO.md` and
`docs/CURRENT_STATE.md` "Adding another line".

## Components

| Layer | Responsibility |
|---|---|
| Flutter UI (`frontend/lib/features/`) | Screens only; no HTTP or socket code |
| Controllers (`frontend/lib/providers/`) | `DriverController`, `PassengerController`, session, route config |
| Repositories (`frontend/lib/repositories/django/`) | Map API/WS data to models; own snapshot + delta sync |
| `frontend/lib/core/network/` | One `http.Client`, `ApiClient` (auth headers, 401 refresh, error envelope), `AuthSessionManager` (JWT + guest token in secure storage) |
| `frontend/lib/services/realtime/` | `RealtimeWebSocketClient` (auth, subscriptions, backoff), `SnapshotDeltaSync`, keyed stores |
| Django views | Thin: validate input, call a domain service, serialize |
| Domain services | `backend/passengers/lifecycle.py` (presence state machine), `backend/drivers/shift.py` (shifts, location) |
| `backend/realtime/` | Group naming, on-commit publisher, WebSocket consumer |
| PostgreSQL + PostGIS | Source of truth; constraints enforce invariants (partial unique indexes, check constraints) |
| Redis | Channel layer, throttle cache (the service polygon is NOT cached here: it is persisted on the Service row) |
| Scheduler | `backend/passengers/management/commands/run_scheduler.py` — presence expiry, stale-driver sweep, hourly retention. Production uses Celery beat instead (`backend/config/celery.py`) |

There is exactly one backend (Django) and one map provider (OpenStreetMap via
`flutter_map`). No Supabase, Firebase, or Google Maps code exists in the
current tree.

## Apps (backend)

| App | Owns |
|---|---|
| `accounts` | Custom `User` model, driver auth |
| `services` | `Service` model (route/area geometry, config), geometry computation, admin tooling to import/verify routes |
| `drivers` | `Driver` model, shift lifecycle, location updates, driver reports, driver visibility to passengers |
| `passengers` | `GuestPassenger`, `PassengerRequest` (presence: WAITING → CANCELLED/EXPIRED), retention |
| `realtime` | WebSocket consumer, group naming, event publisher |
| `common` | Shared exceptions/error envelope, geo helpers, OSRM client (operator route-building only), permissions |

## Presence lifecycle

```
WAITING (= active presence) ──cancel──▶ CANCELLED
                             └─expiry──▶ EXPIRED
```

* One active presence per passenger + service + direction: partial unique
  index in PostgreSQL (`uniq_active_request_per_passenger_partition`).
* "أنا هون" (`passengers/lifecycle.py::wait_here`) is idempotent: called again
  while WAITING it refreshes the exact location and expiry.
* Reads always filter `expires_at > now`, so expired presence never shows
  even if the scheduled expiry job lags.
* A WAITING request may carry `approaching_driver` ("أنا جاي": one driver's manual
  intent signal -- at most one driver per passenger and one passenger per driver,
  cleared automatically; see `REALTIME.md`). It is not a lifecycle state.
* Optional service-area / corridor validation on `wait_here` — see the
  invariants in `AGENTS.md` and current flag values in `CURRENT_STATE.md`.
* Every driver eligible for a partition (same service/direction, on shift,
  inside the service area) sees every active passenger in it, and every
  passenger sees every active driver in their partition — no assignment,
  no per-recipient ownership.

## Driver GPS

`GpsWriteGate` (`frontend/lib/core/utils/gps_write_gate.dart`) decides what
reaches `POST /api/v1/driver/location/` (throttled server-side too):

| Situation | Write |
|---|---|
| moved ≥ 25 m | after ≥ 4 s |
| moved 8–25 m | after ≥ 15 s |
| stationary / jitter | heartbeat every 45 s (server visibility window: 90 s) |

The server stores sparse history (≥ 120 s apart, `DriverLocationEvent`).
Passenger "أنا هون" takes a fresh GPS fix and sends exact coordinates;
nothing is rounded anywhere in the pipeline.

For the dev-only GPS override used in manual multi-browser testing, see
`docs/DEV_TESTING.md`.

## Flutter state and rendering

* Waiting count and driver/passenger markers derive from the same keyed
  realtime store emission (`keyed_realtime_store.dart`), so they can never
  disagree.
* Dashboards `select()` only the state fields they display; the map sits in
  its own consumer and rebuilds only when markers or route change.
* Marker providers (`frontend/lib/providers/map_provider.dart`) return
  value-equal `MarkerList`s, so identical recomputations don't notify.
* `RouteConfig` is cached in `SharedPreferences` per service and refetched
  only when that `Service.version` changes.
* `selectedServiceProvider` is the single source of "which line". It is null
  until the line (and its direction) is chosen, and the router sends every
  map screen to `/service` while it is; `PassengerController` and
  `DriverController` listen to it and, on a change, cancel their
  subscriptions, drop drivers/passengers/request state and the old
  `RouteConfig`, then re-hydrate on the new line. A passenger may not switch
  while waiting, and a driver may not switch while on shift — the latter is
  also enforced server-side in `drivers/shift.py::start_service`.

## Database indexes (passenger requests)

| Query | Index |
|---|---|
| driver snapshot | `request_partition_active_idx (service, direction, expires_at) WHERE active` |
| passenger current request | `uniq_active_request_per_passenger_partition (passenger, service, direction) WHERE active` |
| expiry job | `request_active_expiry_idx (expires_at) WHERE active` |
| retention | `request_terminal_updated_idx (updated_at) WHERE terminal` |
| viewport / corridor / area | GiST on `location`; GiST on `services_service.route_geom` |

`backend/scripts/explain_hot_queries.py` runs EXPLAIN ANALYZE for these
against synthetic data (rolled back afterwards).

## Retention

Configured in `backend/config/settings.py` (`TRANSPORT`), enforced hourly
(`backend/passengers/retention.py`):

| Data | Kept for |
|---|---|
| terminal requests (exact coordinates) | 24 h after last update |
| driver location history | 7 days |
| driver shift reports | 90 days |
| guest identities without an active request | 30 days idle |

## Security

* Driver identity comes from the JWT only; passenger identity from the guest
  token only (the installation id is informational, never trusted alone).
  Guest secrets are stored as SHA-256 hashes.
* Drivers are provisioned by operators (`create_driver` management command,
  Django admin); self-registration is off by default
  (`DRIVER_SELF_REGISTRATION`).
* Server-side partition/area filtering everywhere; drivers never receive a
  passenger's identity, only their presence point (and only when eligible to
  see it — `REALTIME.md`).
* Throttles on: login, token refresh, guest session, wait-here, cancel,
  location.
* Errors are always `{"error": {"code", "message", "details"}}`; clients
  branch on `code`, and `message` is safe to show as-is (Arabic).

## Deployment

Minimum changes from the development setup (see `backend/README.md` for the
full list): `DJANGO_DEBUG=false` with a strong secret key and explicit
`DJANGO_ALLOWED_HOSTS`/`CORS_ALLOWED_ORIGINS`; managed PostgreSQL with the
PostGIS extension and managed Redis (in-memory layers are refused when
`DEBUG=false`); `daphne` behind a TLS proxy that forwards WebSocket upgrades;
Celery worker + beat instead of `run_scheduler`; Flutter release builds with
`--dart-define=API_BASE_URL=...`.
