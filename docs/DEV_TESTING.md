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
| Scheduler | — | `manage.py run_scheduler --interval 5` (5s, not the 30s default — offer timeouts are measured in seconds; see `DISPATCH.md`) |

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
* the geometry cache is keyed by `Service.version`, but a stale process can
  still *compute* a wrong result and cache it under the new version key,
  poisoning it for every other (correct) process too.

Symptom seen in practice: a live API returning a small fallback-circle
`bounds`/`null` `service_area_geojson` right after adding
`service_area_geom`/`office_point`, even from a brand-new `manage.py shell`
— because a stale server had already cached the wrong answer under the new
version key.

## Test suites

Run from `backend/`: `manage.py test` (pytest under the hood, settings
`config.settings_test`, in-memory channel layer + cache — Redis is **not**
required for the test suite even though it is for `runserver`).

Run from `frontend/`: `flutter analyze` then `flutter test`.

See `CURRENT_STATE.md` for current pass counts — update it whenever a test
file is added or removed, don't let it go stale.

## Live smoke scripts (not part of `manage.py test`)

Require a running server (+ real test driver accounts, not committed to the
repo — see "Test credentials" below):

* `backend/scripts/smoke_live_flow.py` — full realtime lifecycle: wait-here,
  offer, acknowledge, pickup nav, cancel, reconnect/resync, revoke.
* `backend/scripts/smoke_dispatch.py` — dispatch-specific: exclusivity,
  decline hand-off, cancel-withdraws-offer.

Both take `--driver <email> --driver2 <email> --password <password>` and hit
`http://127.0.0.1:8000`.

## Manual 3-client dispatch testing (Chrome + Edge + Android phone)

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
prefixed `[DEV-GPS]` (source class, override status) and `[DEV-OFFER]`
(offer stream: WS event received, parsed, published, `hasLiveOffer` gate) —
these are the fastest way to find which stage a "the card isn't showing"
report actually stops at, rather than guessing.

**To remove after a manual test session:** delete
`frontend/lib/services/dev/dev_location_override.dart` and revert the
override block in `locationServiceProvider`
(`frontend/lib/providers/auth_provider.dart`) to `return LocationService();`.
`kDebugMode` already makes it inert in any release build regardless.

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
* Debugging a "the feature isn't working" report by re-reading dispatch/
  ranking logic again when the evidence (server logs, DB state) already
  points elsewhere (e.g. the offer was created and re-offered correctly 8
  times — the bug was purely client-side rendering).
