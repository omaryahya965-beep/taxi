# Architecture

High-level component map and the request lifecycle. For subsystem detail see
`DISPATCH.md`, `MAPS_AND_GEO.md`, `REALTIME.md`. For setup/running see
`backend/README.md` and the root `README.md`.

## Components

| Layer | Responsibility |
|---|---|
| Flutter UI (`frontend/lib/features/`) | Screens only; no HTTP or socket code |
| Controllers (`frontend/lib/providers/`) | `DriverController`, `PassengerController`, session, route config, pickup navigation |
| Repositories (`frontend/lib/repositories/django/`) | Map API/WS data to models; own snapshot + delta sync |
| `frontend/lib/core/network/` | One `http.Client`, `ApiClient` (auth headers, 401 refresh, error envelope), `AuthSessionManager` (JWT + guest token in secure storage) |
| `frontend/lib/services/realtime/` | `RealtimeWebSocketClient` (auth, subscriptions, backoff), `SnapshotDeltaSync`, keyed stores |
| Django views | Thin: validate input, call a domain service, serialize |
| Domain services | `backend/passengers/lifecycle.py` (request state machine), `backend/drivers/shift.py` (shifts, location), `backend/dispatch/service.py` (nearest-driver assignment) |
| `backend/realtime/` | Group naming, on-commit publisher, WebSocket consumer |
| PostgreSQL + PostGIS | Source of truth; constraints enforce invariants (partial unique indexes, check constraints) |
| Redis | Channel layer, cache (incl. geometry cache keyed by `Service.version`), throttle cache |
| Scheduler | `backend/passengers/management/commands/run_scheduler.py` — request expiry, offer timeout/redispatch, stale-driver sweep, hourly retention. Production uses Celery beat instead (`backend/config/celery.py`) |

There is exactly one backend (Django) and one map provider (OpenStreetMap via
`flutter_map`). No Supabase, Firebase, or Google Maps code exists in the
current tree.

## Apps (backend)

| App | Owns |
|---|---|
| `accounts` | Custom `User` model, driver auth |
| `services` | `Service` model (route/area geometry, config), geometry computation, admin tooling to import/verify routes |
| `drivers` | `Driver` model, shift lifecycle, location updates, driver reports |
| `passengers` | `GuestPassenger`, `PassengerRequest`, the WAITING→ACKNOWLEDGED→PICKED_UP state machine, retention |
| `dispatch` | `DriverOffer`, candidate ranking, offer lifecycle — see `DISPATCH.md` |
| `navigation` | Dynamic pickup routing (driver → passenger), separate from the fixed service route |
| `realtime` | WebSocket consumer, group naming, event publisher |
| `common` | Shared exceptions/error envelope, geo helpers, OSRM client, permissions |

## Request lifecycle

```
WAITING ──accept the offer──▶ ACKNOWLEDGED ──pickup──▶ PICKED_UP
   ├──cancel──▶ CANCELLED ◀──cancel──┤
   └──expiry──▶ EXPIRED   ◀──expiry──┘
```

* One active request per passenger + service + direction: partial unique
  index in PostgreSQL (`uniq_active_request_per_passenger_partition`).
* "أنا هون" (`passengers/lifecycle.py::wait_here`) is idempotent; an
  acknowledged request is never reset to waiting.
* Acknowledging requires **both** `transaction.atomic()` + `select_for_update()`
  **and** holding the live dispatch offer for that request — see
  `DISPATCH.md`. A driver who was never offered the passenger gets
  `409 not_offered`; one who was beaten to it gets `409 already_acknowledged`.
  Lock order is always Driver → Request.
* Reads always filter `expires_at > now`, so expired requests never show even
  if the scheduled expiry job lags.
* Optional service-area / corridor validation on `wait_here` — see the
  invariants in `AGENTS.md` and current flag values in `CURRENT_STATE.md`.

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
* `RouteConfig` is cached in `SharedPreferences` and refetched only when
  `Service.version` changes.

## Database indexes (passenger requests)

| Query | Index |
|---|---|
| driver snapshot | `request_partition_active_idx (service, direction, expires_at) WHERE active` |
| passenger current request | `uniq_active_request_per_passenger_partition (passenger, service, direction) WHERE active` |
| expiry job | `request_active_expiry_idx (expires_at) WHERE active` |
| retention | `request_terminal_updated_idx (updated_at) WHERE terminal` |
| viewport / corridor / area | GiST on `location`; GiST on `services_service.route_geom` |
| one pending offer per request | `uniq_pending_offer_per_request` on `dispatch_driveroffer` (see `DISPATCH.md`) |

`backend/scripts/explain_hot_queries.py` runs EXPLAIN ANALYZE for these
against synthetic data (rolled back afterwards).

## Retention

Configured in `backend/config/settings.py` (`TRANSPORT`), enforced hourly
(`backend/passengers/retention.py`):

| Data | Kept for |
|---|---|
| terminal requests (exact pickup coordinates) | 24 h after last update |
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
  passenger's identity, only their pickup point (and only when eligible to
  see it — `DISPATCH.md` / `REALTIME.md`).
* Throttles on: login, token refresh, guest session, wait-here, cancel,
  location, acknowledge, decline, pickup.
* Errors are always `{"error": {"code", "message", "details"}}`; clients
  branch on `code`, and `message` is safe to show as-is (Arabic).

## Deployment

Minimum changes from the development setup (see `backend/README.md §15` for
the full list): `DJANGO_DEBUG=false` with a strong secret key and explicit
`DJANGO_ALLOWED_HOSTS`/`CORS_ALLOWED_ORIGINS`; managed PostgreSQL with the
PostGIS extension and managed Redis (in-memory layers are refused when
`DEBUG=false`); `daphne` behind a TLS proxy that forwards WebSocket upgrades;
Celery worker + beat instead of `run_scheduler`; a self-hosted `OSRM_BASE_URL`;
Flutter release builds with `--dart-define=API_BASE_URL=...`.
