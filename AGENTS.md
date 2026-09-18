# AGENTS.md — start here

This file is an **index + invariant list**, not a tutorial. It exists so a
future agent (or a future you) can pick up this repo without re-deriving the
whole architecture from source.

> **Rule:** before working on a task, read only this file and the doc(s) for
> the subsystem the task touches. Do not load all of `docs/` unless the task
> genuinely spans subsystems (e.g. "add a new realtime event that affects
> dispatch and the map").

## What this project is

A fixed-route ride-coordination app for one real route (Ramallah ↔ Khirbat
al-Tira): passengers press "أنا هون" (I'm here) and wait; the server assigns
the nearest eligible driver; the driver navigates to them. Django REST +
Channels (WebSocket) backend, PostGIS for all geometry/eligibility, Flutter
frontend (driver + passenger, same codebase, role-based).

There is **no other backend** (Supabase, Firebase, mocks) and **no other map
provider** (Google Maps) anywhere in the current code. If you find a stray
reference to either, it's dead and should be removed, not extended.

## Where to look

| Task touches... | Read |
|---|---|
| Nearest-driver assignment, offers, OSRM ranking, exclusivity | `docs/DISPATCH.md` |
| Service-area polygon, route geometry, map framing/masking, driver GPS override | `docs/MAPS_AND_GEO.md` |
| WebSocket events, groups, snapshot/delta sync, privacy of realtime payloads | `docs/REALTIME.md` |
| Running the dev stack, tests, live smoke scripts, dev-only overrides | `docs/DEV_TESTING.md` |
| "Is X currently working? What's the latest test count? What's still open?" | `docs/CURRENT_STATE.md` |
| High-level component map, request lifecycle, retention, deployment | `docs/ARCHITECTURE.md` |
| Full backend setup/API reference | `backend/README.md` |
| Root-level dev quickstart | `README.md` |

## Invariants — do not break these silently

If a change would violate one of these, that's a sign the requirement was
misunderstood, not a green light to "fix" the invariant.

1. **One geometry source of truth.** `Service.route_geom` (primary centerline)
   and `Service.service_area_geom` (traced street network) are independent
   and never mixed. The service-area polygon used for (a) the blue map
   bubble, (b) PostGIS eligibility filtering, (c) camera framing/masking, and
   (d) `outside_service_area` validation is computed in exactly one place:
   `backend/services/geometry.py::service_area_polygon`. Never hardcode
   coordinates or a second polygon in Flutter.

2. **Offer exclusivity is a database property, not a UI property.** Exactly
   one driver may hold a pending offer per request
   (`uniq_pending_offer_per_request`, a partial unique index on
   `dispatch_driveroffer`). `acknowledge_request` re-checks this under
   `select_for_update()` every time. Never gate acknowledgement in Flutter
   only — the server must refuse a non-holder with `409 not_offered`.

3. **Marker visibility ≠ permission to act.** Any eligible driver (same
   service, same direction, on shift, inside the service area) sees a
   WAITING passenger's exact marker. Only the current offer holder sees
   ETA/distance and may accept/decline. These are two different questions
   answered in two different places — see `docs/DISPATCH.md` and
   `docs/REALTIME.md`. Do not collapse them back into one "only the holder
   sees anything" rule (that was a deliberate, later product change).

4. **Exact coordinates never ride on a broadcast group.** A Channels
   `group_send` delivers the same payload to every member, so it can never
   safely carry a location. Real coordinates go out only via serializer
   context (`viewer_driver_id`, `viewer_in_area`) on a per-recipient basis —
   see `passengers/serializers.py::DriverViewRequestSerializer._location_visible`
   and `passengers/lifecycle.py::_broadcast_waiting_location`.

5. **`corridor_validation_enabled` and `area_validation_enabled` are
   independent, both default False, and are only flipped after a human
   visually confirms the geometry.** Never enable either as a side effect of
   an unrelated change. Check current values in `docs/CURRENT_STATE.md`.

6. **`--noreload` Django processes freeze their Python model classes at
   startup.** Any model/migration change requires killing and restarting
   every `runserver`/`run_scheduler` process, and flushing Redis (the
   geometry cache is keyed by `Service.version`, but a stale process can
   still poison it under a new key). See `docs/DEV_TESTING.md`.

7. **Dev-only overrides are compile-time and gated by `kDebugMode`.** The GPS
   override (`frontend/lib/services/dev/dev_location_override.dart`) can
   never affect a release build regardless of what's left in source, and it
   is opt-in per `flutter run` via `--dart-define`, never per-account by
   default. Do not wire a dev override into anything that reads at runtime
   from user/account state — that already caused one debugging cycle (see
   `docs/CURRENT_STATE.md`).

8. **Never commit secrets.** No passwords, tokens, JWTs, or API keys in
   `docs/`, `AGENTS.md`, commit messages, or code comments. Test account
   credentials live outside the repo (see `docs/DEV_TESTING.md` for where).

## Keeping this system alive

After any substantial architectural or behavioral change:
1. Update the relevant subsystem doc under `docs/`.
2. Update `docs/CURRENT_STATE.md` (what works, known issues, test counts,
   feature flags, dev overrides).
3. Keep entries short and reference files/functions
   (`backend/dispatch/service.py::offer_next`) instead of pasting code.
