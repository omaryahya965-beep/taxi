# AGENTS.md — start here

This file is an **index + invariant list**, not a tutorial. It exists so a
future agent (or a future you) can pick up this repo without re-deriving the
whole architecture from source.

> **Rule:** before working on a task, read only this file and the doc(s) for
> the subsystem the task touches. Do not load all of `docs/` unless the task
> genuinely spans subsystems.

## What this project is

A real-time driver–passenger **presence map** for one fixed route (Ramallah
↔ Khirbat al-Tira). Passengers press "أنا هون" (I'm here) to become visible
to drivers; drivers press "ابدأ السيرفس" to see active passengers. That is
the whole product:

* Passenger: "Where are the service cars?"
* Driver: "Where are passengers waiting?"

There is **no driver assignment, offer, claim, or pickup-navigation
concept** — those existed in an earlier revision and were deliberately
removed; see `docs/DISPATCH.md` for what was retired and why. Do not
reintroduce dispatch/matching behavior unless explicitly asked.

Django REST + Channels (WebSocket) backend, PostGIS for all geometry/
eligibility, Flutter frontend (driver + passenger, same codebase,
role-based).

There is **no other backend** (Supabase, Firebase, mocks) and **no other map
provider** (Google Maps) anywhere in the current code. If you find a stray
reference to either, it's dead and should be removed, not extended.

## Where to look

| Task touches... | Read |
|---|---|
| Service-area polygon, route geometry, map framing/masking, driver GPS override | `docs/MAPS_AND_GEO.md` |
| WebSocket events, groups, snapshot/delta sync, privacy of realtime payloads | `docs/REALTIME.md` |
| Running the dev stack, tests, dev-only overrides | `docs/DEV_TESTING.md` |
| "Is X currently working? What's the latest test count? What's still open?" | `docs/CURRENT_STATE.md` |
| High-level component map, presence lifecycle, retention, deployment | `docs/ARCHITECTURE.md` |
| The retired dispatch/offer/pickup-navigation subsystem (historical only) | `docs/DISPATCH.md` |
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

2. **Marker visibility is server-derived, never client-decided.** Any
   eligible driver (same service, same direction, on shift, inside the
   service area) sees a WAITING passenger's exact marker; every eligible
   driver in a passenger's partition sees every active driver. There is no
   "assigned to me" distinction any more — see `docs/REALTIME.md`.

3. **Exact coordinates never ride on a broadcast group.** A Channels
   `group_send` delivers the same payload to every member, so it can never
   safely carry a location. Real coordinates go out only via serializer
   context (`viewer_driver_id`, `viewer_in_area`) on a per-recipient basis —
   see `passengers/serializers.py::DriverViewRequestSerializer._location_visible`
   and `passengers/lifecycle.py::_broadcast_waiting_location`.

4. **`corridor_validation_enabled` and `area_validation_enabled` are
   independent, both default False, and are only flipped after a human
   visually confirms the geometry.** Never enable either as a side effect of
   an unrelated change. Check current values in `docs/CURRENT_STATE.md`.

5. **`--noreload` Django processes freeze their Python model classes at
   startup.** Any model/migration change requires killing and restarting
   every `runserver`/`run_scheduler` process, and flushing Redis (the
   geometry cache is keyed by `Service.version`, but a stale process can
   still poison it under a new key). See `docs/DEV_TESTING.md`.

6. **Dev-only overrides are compile-time and gated by `kDebugMode`.** The GPS
   override (`frontend/lib/services/dev/dev_location_override.dart`) can
   never affect a release build regardless of what's left in source, and it
   is opt-in per `flutter run` via `--dart-define`, never per-account by
   default. Do not wire a dev override into anything that reads at runtime
   from user/account state.

7. **Never commit secrets.** No passwords, tokens, JWTs, or API keys in
   `docs/`, `AGENTS.md`, commit messages, or code comments. Test account
   credentials live outside the repo (see `docs/DEV_TESTING.md` for where).

8. **No driver assignment / dispatch / pickup navigation.** This was
   deliberately removed (`docs/DISPATCH.md`). Do not add nearest-driver
   matching, ride offers, claiming, or dynamic pickup routing back into the
   product without an explicit, unambiguous instruction to do so.

## Legacy, intentionally retained (do not "clean up" without asking)

* `dispatch` Django app (`DriverOffer` model + its one migration): kept so
  existing dev/prod databases don't need a destructive migration. Unused at
  runtime; read-only in the admin.
* `PassengerRequest.acknowledged_by` / `acknowledged_at` / `picked_up_at` /
  `dispatch_started_at` and `Driver.last_assigned_at`: dead columns, never
  written by current code. A presence row only ever moves
  `WAITING → CANCELLED` / `WAITING → EXPIRED` now.

## Keeping this system alive

After any substantial architectural or behavioral change:
1. Update the relevant subsystem doc under `docs/`.
2. Update `docs/CURRENT_STATE.md` (what works, known issues, test counts,
   feature flags, dev overrides).
3. Keep entries short and reference files/functions
   (`backend/passengers/lifecycle.py::wait_here`) instead of pasting code.
