# Dev environment and testing

Owns: how to actually run this thing locally, the gotchas that have wasted
real time in this project, test suites, and the dev-only GPS override. For
full first-time setup see `backend/README.md` and the root `README.md`; this
file is the "what actually goes wrong" supplement.

## Local stack

Portable, not system-installed: PostgreSQL/PostGIS and Redis live under
`.devstack/` and are **not started automatically**.

| Service | Real dev port | Start command |
|---|---|---|
| PostgreSQL (PostGIS) | **5433** (not 5432 — a different, unrelated Postgres may already be listening on 5432; check with `netstat -an \| grep 543`) | `.devstack/pgsql/bin/postgres.exe -D .devstack/data` |
| Redis | 6379 | `.devstack/redis/redis-server.exe --port 6379` |
| Django (ASGI/daphne) | 8000 | `manage.py runserver 0.0.0.0:8000 --noreload` |
| Scheduler | — | `manage.py run_scheduler` (default 30s interval; expires stale presence, sweeps stale drivers, hourly retention) |

`backend/.env` (not committed) points `DATABASE_URL`/`REDIS_URL` at these
ports; `.env.example` shows the shape but a different default port — don't
assume the example matches the real dev `.env`.

## Gotcha: `--noreload` freezes model classes

Any model or migration change requires **killing every running
`runserver`/`run_scheduler` process** and **flushing Redis**
(`redis-cli -p 6379 FLUSHALL`), not just restarting the one you changed.
Reasons this bites:
* a `--noreload` process's Python model classes are fixed at import time —
  it will silently serve stale schema/behavior after a migration;
* (historical) the polygon used to be cached in Redis by `Service.version`; it
  is now stored on the Service row, so a Redis flush is harmless to geometry.
  A stale process can still *write* a wrong polygon on `Service.save()` -- after
  a geometry-code change, restart and run `manage.py regenerate_service_geometry --check`.

Symptom seen in practice: a live API returning a small fallback-circle
`bounds`/`null` `service_area_geojson` right after adding
`service_area_geom`/`office_point`, even from a brand-new `manage.py shell`
— because a stale server had already cached the wrong answer under the new
version key.

## Test suites

Run from `backend/`: `pytest` (settings `config.settings_test`, in-memory
channel layer + cache — Redis is **not** required for the test suite even
though it is for `runserver`).

Run from `frontend/`: `flutter analyze` then `flutter test`.

See `CURRENT_STATE.md` for current pass counts — update it whenever a test
file is added or removed, don't let it go stale.

## Manual 3-client presence testing (Chrome + Edge + Android phone)

Two browser sessions on the same machine share one real GPS source, so they
can never be told apart as separate road positions through real geolocation.
The dev-only fix is `frontend/lib/services/dev/dev_location_override.dart`:
a compile-time, `kDebugMode`-gated `LocationService` replacement, selected
per `flutter run` via dart-define — **not** by which account logs in (an
earlier account-keyed version was fragile: it depended on
`locationServiceProvider` being read after auth state was already loaded,
and on the provider rebuilding + the GPS subscription restarting once login
completed — a compile-time constant sidesteps that entirely).

```
flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:8000 \
  --dart-define=DEV_DRIVER_LAT=<lat> --dart-define=DEV_DRIVER_LNG=<lng>

flutter run -d edge --dart-define=API_BASE_URL=http://localhost:8000 \
  --dart-define=DEV_DRIVER_LAT=<lat2> --dart-define=DEV_DRIVER_LNG=<lng2>
```

Log in with two *different* driver accounts (the override follows the
window/build, not the account). Diagnostics print to the browser console
prefixed `[DEV-GPS]` — the fastest way to find which stage a "the marker
isn't showing" report actually stops at, rather than guessing. On launch,
each session prints one of:

```
[DEV-GPS] ACTIVE lat=31.902012 lng=35.202629
[DEV-GPS] INACTIVE (real GPS)
```

and, the moment "ابدأ السيرفس" is pressed, the exact coordinate it is about
to send:

```
[DEV-GPS] POST driver/location lat=31.902012 lng=35.202629
```

**Always check that line first when two dev sessions seem to end up at the
same place.** The dart-define mechanism itself is fully deterministic per
process — verified by compiling `flutter build web --debug` twice with
different `DEV_DRIVER_LAT/LNG` values and confirming each bundle embeds only
its own coordinate — so "both browsers show the same position" is never the
override silently doing the wrong thing; it means the override was **not
actually active** in one (or both) of the sessions, and real browser
geolocation took over for both instead (which, run from the same physical
machine, resolves to the same OS/network-based position — exactly why they
then look identical). The single most common way this happens:

**A running `flutter run` session cannot pick up new `--dart-define` values
via hot reload (`r`) or hot restart (`R`).** Dart-defines are fixed at the
process's initial compile. If you need different coordinates, fully quit
that session (`q`) and start a brand-new `flutter run` — reusing an
already-open Chrome/Edge window (or the same terminal's `r`/`R`) keeps the
old (or absent) dart-defines. Confirm the `ACTIVE lat=... lng=...` line
before trusting the marker positions.

### Verified test coordinates per line

The override is line-agnostic (it only ever replaces the GPS source; which
service the driver joins is still chosen on the selection screen), so the
same two builds work for either line — just pick the driver account's line
in the app after logging in. Every coordinate below was derived from that
line's own **authoritative, already-imported** geometry and checked with
`services.geometry.covers_point` against that line's own polygon — never
guessed, and never borrowed from the other line.

**رام الله ↔ خربة الطيرة** (`ramallah-khirbat-al-tira`):

```
flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:8000 \
  --dart-define=DEV_DRIVER_LAT=31.907176 --dart-define=DEV_DRIVER_LNG=35.201747
```

**رام الله ↔ بطن الهوى** (`ramallah-batn-al-hawa`):

```
flutter run -d chrome --dart-define=API_BASE_URL=http://localhost:8000 \
  --dart-define=DEV_DRIVER_LAT=31.902012 --dart-define=DEV_DRIVER_LNG=35.202629

flutter run -d edge --dart-define=API_BASE_URL=http://localhost:8000 \
  --dart-define=DEV_DRIVER_LAT=31.903388 --dart-define=DEV_DRIVER_LNG=35.187804
```

| Point | Coordinates | Source | Inside Batin polygon | Inside Tira polygon |
|---|---|---|---|---|
| Driver A (Chrome) | 31.902012, 35.202629 | `route_geom[0]` — the route's Ramallah end, near the office | **True** | False |
| Driver B (Edge) | 31.903388, 35.187804 | a `service_area_geom` network vertex at the route's far (west) end, ~1.4 km from A | **True** | False |
| Outside-area negative test | 31.9054637, 35.2018951 | Khirbat al-Tira's own `office_point` — a real place, deliberately outside Batin's polygon | **False** | True |

All three were verified against the live `service_area_polygon` for each
service (`manage.py shell` + `services.geometry.covers_point`), not assumed
from the raw geometry, and **re-verified again after Batin's
`service_area_width_m` changed from 300 m to 200 m** (2026-09-19): all three
classifications are unchanged (A and B still inside, the negative test still
outside) because A and B sit exactly on `route_geom`/`service_area_geom`
vertices, which any positive buffer width always covers. Re-verify again
after any future re-import or width change for that line.

**To remove after a manual test session:** delete
`frontend/lib/services/dev/dev_location_override.dart` and revert the
override block in `locationServiceProvider`
(`frontend/lib/providers/auth_provider.dart`) to `return LocationService();`.
`kDebugMode` already makes it inert in any release build regardless.

## Latency diagnostics (explicit actions)

Server: `LATENCY_LOGS=true manage.py runserver ...`. Client:
`flutter run ... --dart-define=DEV_LATENCY_LOGS=true` (works in debug and
`--profile`, never release). Press an action on one client and grep both
consoles/server log for the same `[LATENCY][<id>]`: tap, gps-reused|gps-acquired,
request-send, response-received (acting client); request-received,
group_send-begin/done, handler-done (server); ws-recv, keyed-store-updated,
emitted, frame-rendered (receiving client). Stamps are epoch ms, so on one
machine they subtract directly. Distinguish: slow `gps-acquired` = GPS; large
request-send -> request-received gap = network/dev server; large
group_send-done -> ws-recv = Redis/WebSocket; large emitted -> frame-rendered
= Flutter rendering.

## Test credentials

Never stored in this repo or in `docs/`. Driver test accounts used across
the smoke scripts and manual testing exist only in the local dev database
(seeded via `manage.py create_driver` or the admin) and in the operator's
own password manager / scratch notes outside version control.

## Known recurring mistakes (don't repeat these)

* Assuming a layout crash is "probably fine" because the app *mostly*
  renders — a `RenderFlex` overflow or an infinite-`BoxConstraints` crash
  inside one widget (e.g. a themed `OutlinedButton` with
  `minimumSize: Size.fromHeight(...)` used as a bare `Row` child with no
  `Expanded`) can silently kill an entire card's render tree. Reproduce with
  a widget test using the **real app theme**, not the `MaterialApp` default
  — a bare default theme will not exercise a theme-level bug at all.
* Debugging a "the feature isn't working" report by re-reading domain logic
  again when the evidence (server logs, DB state) already points elsewhere
  (e.g. the presence row was created and broadcast correctly — the bug was
  purely client-side rendering).
