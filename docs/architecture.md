# Architecture

## Components

| Layer | Responsibility |
|---|---|
| Flutter UI (`features/`) | Screens only; no HTTP or socket code |
| Controllers (`providers/`) | `PassengerController`, `DriverController`, session, route config |
| Repositories (`repositories/django/`) | Map API/WS data to models; own snapshot + delta sync |
| `core/network/` | One `http.Client`, `ApiClient` (auth headers, 401 refresh, error envelope), `AuthSessionManager` (JWT + guest token in secure storage) |
| `services/realtime/` | `RealtimeWebSocketClient` (auth, subscriptions, backoff), `SnapshotDeltaSync`, keyed stores |
| Django views | Thin: validate input, call domain services, serialize |
| Domain services | `passengers/lifecycle.py` (request state machine), `drivers/shift.py` (shifts, location) |
| `realtime/` | Group naming, on-commit publisher, WebSocket consumer |
| PostgreSQL + PostGIS | Source of truth; constraints enforce invariants |
| Redis | Channel layer, throttle cache, Celery broker |
| Scheduler | Expiry (30 s), stale drivers (60 s), retention (hourly) |

## Request lifecycle

```
WAITING ──accept the offer──▶ ACKNOWLEDGED ──pickup──▶ PICKED_UP
   ├──cancel──▶ CANCELLED ◀──cancel──┤
   └──expiry──▶ EXPIRED   ◀──expiry──┘
```

* One active request per passenger + service + direction: partial unique index in PostgreSQL.
* "أنا هون" is idempotent; an acknowledged request is never reset to waiting.
* Acknowledge = `transaction.atomic()` + `select_for_update()`, and additionally requires the
  live dispatch offer for that request: a driver who was not offered the passenger gets
  `409 not_offered`, one who was beaten to it `409 already_acknowledged`. Lock order
  Driver → Request everywhere.
* Reads always filter `expires_at > now`, so expired requests never show even if the job lags.

## Realtime

* Groups: `service_<id>_<direction>` (passenger events, active drivers of that partition only),
  `service_<id>_<direction>_fleet` (driver positions), `guest_<id>`, `user_<id>`.
* Events are published **after commit** by the server for every transition (including the
  expiry job), never by clients.
* Payloads: add/update/acknowledge carry the request fields drivers need (no passenger identity);
  removals (`passenger_removed`, `passenger_picked_up`) carry only `{id, status, updated_at}`.
* Dispatch events are targeted, not broadcast: `passenger_offer`, `passenger_offer_expired` and
  `passenger_offer_revoked` go to the single offered driver's `user_<id>` group, and
  `searching_driver` goes to the waiting passenger's `guest_<id>` group.
* Client contract: after every `subscribed` frame (connect, reconnect, re-subscribe after
  revoke) load one REST snapshot, replay deltas buffered meanwhile, then apply deltas keyed by id.
  Removal tombstones stop a stale snapshot from resurrecting a marker.
* Reconnect: exponential backoff with jitter (1 s → 30 s cap); close code 4401 refreshes the token first.
* Partition change (end service, direction switch, stale driver): server revokes the
  `passengers` subscription; the client re-subscribes and receives the new partition or a denial.
* One socket per signed-in role; it closes 20 s after its last subscription is removed.
* No polling: the only timers are local (expiry pruning every 30 s, driver-visibility pruning
  every 30 s, WS ping every 25 s, driver GPS heartbeat check every 15 s).

## Dispatch

```
"أنا هون" ─▶ PostGIS shortlist (top 5) ─▶ OSRM /table (one call) ─▶ rank by road ETA
                                                                      └─▶ offer #1 only
                                                    accept / decline / timeout ─▶ offer #2 …
```

* Eligibility is decided in SQL: same service and direction, on shift, fresh GPS, seats free,
  inside the service-area polygon, not already carrying another passenger. Out-of-area drivers and
  requests are never sent to a client and then hidden there.
* Ranking uses real driving time from a single OSRM matrix call, never one route call per driver
  and never straight-line distance alone. A dead router degrades to geodesic ranking
  (`ranking_source = straight_line`) rather than failing the passenger.
* Fairness (longest-idle driver first) only orders drivers whose ETAs are already within
  `DISPATCH_FAIRNESS_TIE_SECONDS`; it never lets a clearly farther driver win.
* Exclusivity is enforced by the partial unique index `uniq_pending_offer_per_request`, so "only
  one driver may accept" is a property of the database rather than of the UI. Offer state lives in
  `dispatch_driveroffer` and is kept separate from `PassengerRequest.acknowledged_by`.
* Offers lapse after `DISPATCH_OFFER_TIMEOUT_SECONDS`; the scheduler expires them and advances to
  the next candidate, and restarts a round for requests left unassigned. Because that granularity
  is seconds, the scheduler runs on a short interval (`--interval 5`).
* Terminal states (cancel, expiry, pickup) withdraw any live offer and notify the driver.

## Service map and pickup navigation

**Service map (both apps).** One `RouteConfig` from `GET /services/{id}/` drives both dashboards:
subtle service route line (`route_geojson`, the single PRIMARY centerline), faint service-area
patches (`service_area_geojson` — one or more polygons: `RouteConfig.serviceAreaShapes`, a
`List<List<LatLngPoint>>` because the backend can legitimately return several disjoint polygons
when the traced streets aren't all connected to the primary route), a static office/reference
landmark (`office`, non-interactive), and a camera fitted to `bounds` (service area +
`map_padding_m`). Cached locally by `Service.version`; no coordinates are hardcoded in Flutter
(the passenger map falls back to the service center, not a constant) — refining the real route or
service-area network later is a backend-only change (admin, management commands, or the
`/service-area/` endpoint), never a Flutter code change.

Two input geometries are independent on the backend and never mixed: `Service.route_geom` (the
single driving line) and `Service.service_area_geom` (an optional `MultiLineString` — the broader
network of covered streets around it, traced separately). `services/geometry.py` buffers the union
of whichever are set into the service-area polygon/bounds; see backend/README §12.

**Driver navigation mode** (`providers/pickup_navigation_provider.dart`):

```
driver acknowledges ("أنا جاي") → request acknowledged by me appears in the realtime store
  → PickupTarget set → sync driver location → GET /navigation/pickup-route/
  → strong blue route + distance/ETA panel + "تم الالتقاط"
GPS updates → ReroutePolicy → reroute only when justified
request picked_up / cancelled / expired (removed from store)
  → target cleared, route discarded (late responses ignored), retries cancelled → normal map
```

Rerouting rules (`core/utils/reroute_policy.dart`, driver defaults):

| Rule | Threshold |
|---|---|
| never faster than | 10 s between requests (success or failure) |
| off route | driver > 60 m from the route polyline |
| moved | driver > 300 m from the route origin (refreshes ETA) |
| stale | route older than 90 s **and** driver moved > 25 m |
| failure backoff | 5 s, 10 s, 20 s, 40 s, 60 s cap; not for "request no longer navigable" errors |

On routing failure the acknowledged state is untouched: markers stay, a dashed straight line
shows the relationship, and the panel shows "تعذر تحديث مسار الوصول".

Camera: navigation start (and the first route) frames driver + passenger + route; manual pan/zoom
stops any following; the recenter button (navigation icon) switches to following the vehicle at
the current zoom. The driver's marker rotates with the device heading (or the bearing between
fixes when the device reports none).

**Passenger acknowledged view** (`providers/passenger_eta_provider.dart`): "السائق جاي إليك",
the coming driver highlighted with live position/heading from the fleet stream, distance and ETA
from the same endpoint (lighter route preview). Refresh policy: at most every 20 s, when the driver
is > 120 m off the route, > 200 m from its origin, or the estimate is > 60 s old and the driver moved.
Cleared immediately on any terminal state.

## Driver GPS

`GpsWriteGate` decides what reaches `POST /driver/location/` (throttled server-side too):

| Situation | Write |
|---|---|
| moved ≥ 25 m | after ≥ 4 s |
| moved 8–25 m | after ≥ 15 s |
| stationary / jitter | heartbeat every 45 s (server visibility window: 90 s) |

The server stores sparse history (≥ 120 s apart). Passenger "أنا هون" takes a fresh fix and sends
exact coordinates; nothing is rounded.

## Flutter state and rendering

* Waiting count and driver markers derive from the same keyed store emission.
* Dashboards watch only the fields they display (`select` on records); the map sits in its own
  `Consumer` and rebuilds only when markers or route change.
* Marker providers return value-equal `MarkerList`s, so identical recomputations do not notify.
* The map caches the route polyline per `RouteConfig` and rebuilt markers per marker set /
  clustering zoom step (clustering only applies to ≥ 11 markers).
* `RouteConfig` is cached in SharedPreferences and refetched only when `Service.version` changes.

## Database indexes (passenger requests)

| Query | Index |
|---|---|
| driver snapshot | `request_partition_active_idx (service, direction, expires_at) WHERE active` |
| passenger current request | `uniq_active_request_per_passenger_partition (passenger, service, direction) WHERE active` |
| expiry job | `request_active_expiry_idx (expires_at) WHERE active` |
| retention | `request_terminal_updated_idx (updated_at) WHERE terminal` |
| viewport / corridor | GiST on `location`; GiST on `services_service.route_geom` |

`backend/scripts/explain_hot_queries.py` runs EXPLAIN ANALYZE for these on 50k synthetic rows
(rolled back). Measured on the dev stack: snapshot 0.03 ms, current request 0.02 ms, expiry
batch 0.6 ms.

## Retention

Configured in `backend/config/settings.py` (`TRANSPORT`), enforced hourly:

| Data | Kept for |
|---|---|
| terminal requests (exact pickup coordinates) | 24 h after last update |
| driver location history | 7 days |
| driver shift reports | 90 days |
| guest identities without an active request | 30 days idle |

## Security

* Driver identity from the JWT only; passenger identity from the guest token only
  (the installation id is informational). Guest secrets are stored as SHA-256 hashes.
* Drivers are provisioned by operators (`create_driver`, admin); self-registration is off.
* Server-side filtering for every partition; drivers never receive passenger ids.
* Throttles: login, token refresh, guest session, wait-here, cancel, location, acknowledge, pickup.
* Errors: `{"error": {"code", "message", "details"}}`; clients branch on `code`, show `message`.

## Deployment

Minimum changes from the development setup:

1. `DJANGO_DEBUG=false`, strong `DJANGO_SECRET_KEY` (startup fails otherwise).
2. `DJANGO_ALLOWED_HOSTS=api.example.com` (no `*`; startup fails otherwise),
   `CORS_ALLOWED_ORIGINS=https://app.example.com` for Flutter Web,
   `CSRF_TRUSTED_ORIGINS=https://api.example.com` for the admin.
3. `DATABASE_URL` → managed PostgreSQL with `CREATE EXTENSION postgis` done by an admin; the
   app role does not need superuser.
4. `REDIS_URL` → managed Redis (in-memory layers are refused in production).
5. Run `daphne -b 0.0.0.0 -p 8000 config.asgi:application` (several instances are fine) behind a
   TLS proxy that forwards `X-Forwarded-Proto` and WebSocket upgrades;
   `SECURE_SSL_REDIRECT=true`, `SECURE_HSTS_SECONDS` once HTTPS is confirmed.
6. `celery -A config worker` and `celery -A config beat` (one beat instance) instead of `run_scheduler`.
7. `python manage.py collectstatic` for the admin; `OSRM_BASE_URL` → self-hosted OSRM.
8. Flutter release builds: `--dart-define=API_BASE_URL=https://api.example.com`.
