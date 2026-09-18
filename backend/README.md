# Backend: Django + PostgreSQL/PostGIS + Channels

Server-authoritative backend for the fixed-route service app (رام الله ↔ خربة الطيرة).

```
Flutter ──REST──▶ Django REST Framework ──▶ PostgreSQL + PostGIS
   ▲                     │ on_commit
   └──WebSocket── Django Channels ◀── Redis (channel layer, throttle cache, Celery broker)
                         ▲
              Celery beat / run_scheduler (expiry, stale drivers, retention)
```

Architecture overview, performance and deployment notes: [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md).

## Layout

```
backend/
  manage.py
  config/       settings, settings_test, urls, asgi (HTTP + WS), celery
  common/       error envelope, geo validation, permissions, choices, health
  accounts/     User (email login), driver JWT login/refresh/logout
  services/     Service model (LineString route, config, version), admin, route tooling (OSRM)
  drivers/      Driver, DriverLocationEvent, DriverReport, shift logic, driver endpoints
  passengers/   GuestPassenger, PassengerRequest, lifecycle state machine, expiry, retention
  realtime/     WebSocket consumer, group naming, on-commit publisher
  dispatch/     legacy DriverOffer model only (retained, unused) -- see docs/DISPATCH.md
  tests/        pytest suite (PostGIS + channels)
  scripts/      explain_hot_queries.py (EXPLAIN ANALYZE of hot queries on synthetic data, rolled back)
```

This is a presence-only live map, not a ride-dispatch system: a passenger presses
"أنا هون" to become visible to drivers, and a driver presses "ابدأ السيرفس" to see
active passengers. There is no driver assignment, offer, claim, or pickup-navigation
concept -- see `docs/DISPATCH.md` for the retired subsystem and why it was removed.

## 1. Prerequisites

| Component | Version | Notes |
|---|---|---|
| Python | 3.12+ (tested 3.13) | |
| PostgreSQL | 16/17 | with **PostGIS 3.x** |
| Redis | 5+ | channel layer, cache, Celery broker |
| GDAL + GEOS | native libs | required by GeoDjango |

### Option A: Docker

```bash
cd backend
docker compose up -d          # postgis/postgis:17-3.5 on 5432, redis:7 on 6379
```

### Option B: Windows without Docker

1. **PostgreSQL + PostGIS**: install PostgreSQL 17 (EDB installer), then run *Stack Builder →
   Spatial Extensions → PostGIS 3.x* (needs admin). Or unzip
   `postgis-bundle-pg17-3.x.zip` from https://download.osgeo.org/postgis/windows/pg17/
   into the PostgreSQL install folder.
2. **Redis**: Memurai/tporadowski Redis for Windows zip, or Redis inside WSL.
3. **GDAL/GEOS**: `pip install` the matching GDAL wheel from
   https://github.com/cgohlke/geospatial-wheels/releases (e.g. `gdal-3.x-cp313-cp313-win_amd64.whl`).
   Settings auto-detect `gdal*.dll` and `geos_c.dll` inside the wheel.

This repo's machine uses a portable, no-admin stack in `.devstack/` (PostgreSQL 17 + PostGIS 3.6
on **port 5433**, Redis on 6379): `powershell -ExecutionPolicy Bypass -File scripts\devstack.ps1 start`.

### Option C: Linux/macOS

```bash
sudo apt install postgresql-17-postgis-3 redis-server gdal-bin libgdal-dev   # Debian/Ubuntu
brew install postgis redis gdal                                            # macOS
```

## 2. Database

```sql
-- as a PostgreSQL superuser
CREATE ROLE taxi LOGIN PASSWORD 'change-me';
CREATE DATABASE taxi_db OWNER taxi;
\c taxi_db
CREATE EXTENSION IF NOT EXISTS postgis;
-- running the test suite creates test_taxi_db + the extension: give the dev role
-- CREATEDB (and SUPERUSER on a local dev machine only, since PostGIS is not a trusted extension)
ALTER ROLE taxi CREATEDB;
```

## 3. Django setup

```bash
cd backend
python -m venv .venv
# Windows: .venv\Scripts\activate    Linux/macOS: source .venv/bin/activate
pip install -r requirements-dev.txt
copy .env.example .env               # cp on Linux/macOS; then set DATABASE_URL, DJANGO_SECRET_KEY
python manage.py migrate
python manage.py seed_services       # Ramallah ↔ Khirbat al-Tira (no geometry yet)
python manage.py createsuperuser     # admin at http://localhost:8000/admin/
python manage.py create_driver --email driver1@example.com --password "…" --name "…" --vehicle "R-101" --seats 7
```

On Windows set `PYTHONUTF8=1` so commands can print Arabic text.

## 4. Run

| Process | Command |
|---|---|
| API + WebSockets (ASGI via Daphne) | `python manage.py runserver 0.0.0.0:8000` |
| Scheduled jobs, **dev** | `python manage.py run_scheduler` |
| Scheduled jobs, **production** | `celery -A config worker -l info` and `celery -A config beat -l info` |

On Windows Celery needs `--pool=solo`, and beat must run as its own process (`-B` is not supported).
Production ASGI: `daphne -b 0.0.0.0 -p 8000 config.asgi:application` (or uvicorn/gunicorn) behind TLS.

Health check: `GET http://localhost:8000/api/health/`

## 5. Tests

```bash
python manage.py check
python manage.py makemigrations --check
pytest                                  # runs against config.settings_test: auth, guest session,
                                        # presence lifecycle, uniqueness, races, PostGIS, indexes, WebSockets
pytest -k websocket                     # or any -k filter
```

## 6. Data model

| Table | Key points |
|---|---|
| `services_service` | `route_geom LineString(4326)`, `service_area_geom MultiLineString(4326)`, `office_point`, `route_waypoints`, `route_verified`, corridor width/flag, `area_validation_enabled`, area width/padding, TTLs, zooms, `version` (auto-bumped on config change). DB check: corridor validation requires a verified route. |
| `drivers_driver` | 1:1 user; `service`, `direction`, `status offline/online/busy`, `location Point(4326)` (GiST), `available_seats`, `last_seen`. DB check: on-shift ⇒ has partition. `last_assigned_at` is a legacy dispatch-fairness column, retained but never written. |
| `passengers_guestpassenger` | opaque guest identity; only SHA-256 of the token secret is stored. |
| `passengers_passengerrequest` | `location Point(4326)` exact (GiST), `status` (only `waiting`/`cancelled`/`expired` are written now), timestamps, `expires_at`. **Partial unique index** `(passenger, service, direction) WHERE status IN (waiting, acknowledged)`. Partial indexes (active rows) for the partition snapshot and expiry job; partial index (terminal rows) for retention. `acknowledged_by`, `acknowledged_at`, `picked_up_at`, `dispatch_started_at` are legacy dispatch columns, retained but never written -- see docs/DISPATCH.md. |
| `dispatch_driveroffer` | **legacy, unused at runtime** (see docs/DISPATCH.md) -- one offer of a request to one driver: `rank`, `eta_seconds`, `distance_m`, `ranking_source`, `status`, `expires_at`. Table and rows are retained for historical inspection only. |
| `drivers_driverlocationevent` | sparse history (server-throttled), pruned after 7 days. |
| `drivers_driverreport` | shift reports, pruned after 90 days. |

## 7. Authentication

* **Driver**: `POST /api/auth/driver/login/` returns `access` (15 min) + `refresh` (30 days, rotated and
  blacklisted after use). Header `Authorization: Bearer <access>`. Accounts are provisioned by the
  operator (`create_driver` / admin); self-registration is off (`DRIVER_SELF_REGISTRATION=false`).
* **Passenger**: `POST /api/v1/passenger/session/ {installation_id, guest_token?}`. A valid stored
  token restores the same guest; otherwise a new guest + token is issued. Header
  `Authorization: Guest g1.<guest_id>.<secret>`. The installation id alone never grants identity.

Driver identity, passenger ownership, partition (service + direction) and every status transition
are derived and validated on the server.

## 8. REST API

All errors: `{"error": {"code": "<stable_code>", "message": "<Arabic text>", "details": {…}}}`.

| Method | Path | Auth | Purpose |
|---|---|---|---|
| GET | `/api/health/` | — | liveness + PostGIS version |
| POST | `/api/auth/driver/login/` | — | JWT pair + driver profile (throttled) |
| POST | `/api/auth/token/refresh/` | — | rotate refresh token |
| POST | `/api/auth/logout/` | driver | blacklist refresh token |
| GET | `/api/auth/me/` | driver | account + driver |
| GET | `/api/v1/services/` | — | active services |
| GET | `/api/v1/services/{id}/` | — | service + `route_geojson` (centerline), `service_area_geojson` (corridor), `bounds` (camera focus), `center` |
| PUT | `/api/v1/services/{id}/route/` | staff | replace route geometry (stored unverified) |
| GET | `/api/v1/services/{id}/drivers/?direction=` | guest/driver | visible drivers |
| POST | `/api/v1/passenger/session/` | — | create/restore guest session |
| GET | `/api/v1/passenger/request/current/?service_id=&direction=` | guest | own active request (direction optional) |
| POST | `/api/v1/passenger/wait-here/` | guest | idempotent "أنا هون" (201 created / 200 refreshed or unchanged) |
| POST | `/api/v1/passenger/request/{id}/cancel/` | guest (owner) | cancel |
| GET/PATCH | `/api/v1/driver/me/` | driver | profile, vehicle, seats |
| POST | `/api/v1/driver/start-service/` | driver | `{service_id, direction, latitude, longitude, available_seats?}` |
| POST | `/api/v1/driver/end-service/` | driver | go offline |
| POST | `/api/v1/driver/location/` | driver | `{latitude, longitude, available_seats?}` (throttled) |
| GET | `/api/v1/driver/passengers/?bbox=swLng,swLat,neLng,neLat` | driver | snapshot of active passenger presence in the driver's own partition |
| POST | `/api/v1/driver/reports/` | driver | shift report |

Frequent error codes: `invalid_coordinates`, `invalid_direction`, `service_not_found`,
`outside_corridor` (422), `outside_service_area` (422), `request_not_found`, `request_expired`,
`invalid_transition`, `driver_not_active`, `not_a_driver`, `invalid_credentials`, `token_not_valid`,
`rate_limited` (429), `validation_error`.

## 9. Passenger presence lifecycle

```
WAITING (= active presence) ──cancel (owner)──▶ CANCELLED
                             └─expires_at ≤ now─▶ EXPIRED
```

* "أنا هون" with no active presence creates WAITING; called again while WAITING it refreshes the
  exact location + TTL (idempotent).
* Reads always filter `expires_at > now`, so expired rows never appear even before the job runs.
  The job (every 30 s, `passengers.lifecycle.expire_due_requests`) transitions them to EXPIRED and
  broadcasts `passenger_removed`.
* Corridor validation (PostGIS geography distance to `route_geom`) runs only when
  `corridor_validation_enabled` **and** `route_verified`. Service-area validation is separate and
  runs only when `area_validation_enabled`: it tests the point against the drawn service-area
  polygon — the same shape both apps shade — and raises `outside_service_area`.
* There is no driver assignment: every driver in the partition (same service/direction, on shift,
  inside the service area) sees every active passenger equally. See `docs/DISPATCH.md` for the
  retired offer/acknowledge/pickup subsystem this replaced.

## 10. WebSocket protocol: `ws://<host>/ws/v1/realtime/`

```jsonc
// 1) first frame, within 10 s
→ {"action":"auth","scheme":"bearer","token":"<access>"}      // or "guest" + guest token
← {"type":"auth_ok","role":"driver"}

// 2) subscribe
→ {"action":"subscribe","topic":"passengers"}                  // driver; partition derived from DB
→ {"action":"subscribe","topic":"fleet","service_id":"…","direction":"a_to_b"}
→ {"action":"subscribe","topic":"my_requests"}                 // passenger
← {"type":"subscribed","topic":"passengers","service_id":"…","direction":"a_to_b"}
← {"type":"subscription_denied","topic":"passengers","code":"driver_not_active"}
← {"type":"subscription_revoked","topic":"passengers","reason":"service_ended|partition_changed|stale"}

// 3) events (emitted by the server after DB commit)
← {"type":"passenger_added","topic":"passengers","event_id":"…","occurred_at":"…",
   "service_id":"…","direction":"a_to_b","data":{…request…}}
   types: passenger_added | passenger_updated | passenger_removed (+"reason": cancelled|expired) |
          driver_updated | driver_removed

// the partition-wide broadcast above never carries a location; every eligible
// driver additionally gets one individually-targeted copy (to their own
// user_<id> group) with the real point -- see docs/REALTIME.md

→ {"action":"ping"}   ← {"type":"pong"}
```

Groups: `service_<id>_<direction>` (passenger events; active drivers of that partition only),
`service_<id>_<direction>_fleet` (driver events), `guest_<id>`, `user_<id>`.
Close codes: 4401 auth failed/expired, 4408 auth timeout, 4400 protocol error.

Removal events (`passenger_removed`, `passenger_picked_up`) carry only `{"id", "status", "updated_at"}`.

**Client contract:** after every `subscribed` (first connect, reconnect, re-subscribe after
revoke) fetch the REST snapshot, then apply deltas keyed by id. Events missed while
disconnected are not replayed.

## 11. Route geometry (Khirbat al-Tira)

The route must follow the real road, so it is built from **ordered mandatory waypoints**
(start, every junction the service passes, end), never from two endpoints alone.

1. Fill real coordinates in `services/route_data/ramallah_khirbat_al_tira.waypoints.json`
   (the file ships as an unverified draft; the command refuses placeholders).
2. Dry run + preview:
   `python manage.py build_route_osrm --service ramallah-khirbat-al-tira --waypoints services/route_data/ramallah_khirbat_al_tira.waypoints.json`
   and open `route_previews/ramallah-khirbat-al-tira.geojson` in https://geojson.io.
3. Save (stored **unverified**, version bumps, Flutter refetches):
   add `--save`.
4. After checking every street on the map:
   `python manage.py verify_route --service ramallah-khirbat-al-tira`
   and only then optionally `--enable-corridor --corridor-width 300`.

Alternatives: Admin → Services (map widget, paste GeoJSON, actions *Rebuild from OSRM* /
*Mark verified*), `import_route_geojson --file`, or `PUT /api/v1/services/{id}/route/` (staff).
Set `OSRM_BASE_URL` to a self-hosted OSRM for production; the public demo server is rate-limited.

## 12. Map geometry: two independent input geometries

There is one route -- the fixed service line -- shown as visual map context on both apps. There is
no dynamic pickup route: navigation is not a feature of this product (see docs/DISPATCH.md).

| Field | What it is | Required |
|---|---|---|
| `Service.route_geom` | PRIMARY centerline: the single driving line رام الله ↔ خربة الطيرة | yes, for a usable route |
| `Service.service_area_geom` | optional MultiLineString: the broader network of covered streets around it (e.g. traced from a reference map showing several connected streets, not just one line) | no |
| `Service.office_point` | optional reference anchor (e.g. dispatch office); shown to both apps as a static landmark, used as the expected first OSRM waypoint | no |

The **service area polygon** (`service_area_geojson`) is `ST_Buffer` (`quad_segs=8`, so corners are
smooth rather than faceted) of the union of whichever of `route_geom` / `service_area_geom` are set,
by `service_area_width_m`. The camera `bounds` add `map_padding_m` on top.

Tuning it is a visual decision, and the two ends of the range both look wrong: a small width
(≲60 m) hugs each street as a thin ribbon, while a large one (≳400 m) swells into a blob that
covers streets the service does not serve. The live Ramallah ↔ Khirbat al-Tira service uses
**200 m** with **250 m** padding, which reads as a soft coverage bubble around the traced streets
(one connected polygon, ~2.9 km², 182 points) while leaving OSM labels readable underneath. The
same polygon is what the server tests points against, so the shaded zone and the enforced zone can
never drift apart. Everything is computed in PostGIS on the geography type,
cached per `Service.version`, editable in the admin, and used **identically** by passenger and
driver. None of this rejects passengers: `corridor_width_m` / `corridor_validation_enabled` remain
the separate (still disabled) validation, gated on `route_verified`.

`office_point` never affects bounds/version/caching — it is read straight from the model.

**Providing the data** (admin → Services, or via management commands / API):
* Primary route: `route_waypoints` + *"Rebuild from OSRM"* action, or paste GeoJSON into
  `route_geojson_input` (as before).
* Service area network: paste a GeoJSON `FeatureCollection` of separate `LineString` features (one
  per covered street — do not merge them by hand) into `service_area_geojson_input`, or
  `python manage.py import_service_area_geojson --service <slug> --file <path>`, or
  `PUT /api/v1/services/{id}/service-area/` (staff-only, same auth as the route endpoint). A
  template with the exact workflow is at
  `services/route_data/ramallah_khirbat_al_tira.service_area.example.geojson`.
* `office_point`: set directly on the map widget in the admin. `rebuild_route_from_osrm` warns
  (does not block) if the first waypoint ends up more than 150 m from it.

None of this touches `route_verified` or `corridor_validation_enabled` except the primary-route
paste/rebuild path (unchanged from before).

Drivers may send `heading` (0–360°) with `POST /driver/location/`; it is published in
`driver_updated` so vehicle markers rotate.

## 13. Retention

Periods are defined once in `config/settings.py` (`TRANSPORT`, overridable via environment).

`run_retention_cleanup` (hourly): terminal requests older than `PASSENGER_REQUEST_RETENTION_HOURS`
(24), driver location history older than 7 days, reports older than 90 days, guest sessions idle
for 30 days with no active request.

## 14. Moving to hosted PostgreSQL

Point `DATABASE_URL` at any PostGIS-enabled PostgreSQL (RDS, Cloud SQL, Azure,
Neon…), run `CREATE EXTENSION postgis;` once as an admin, then `python manage.py migrate`.
Use a non-superuser app role in production. Set `REDIS_URL` to a managed Redis.
No application changes are needed.
