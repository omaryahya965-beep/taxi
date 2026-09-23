# Realtime

Owns: the WebSocket protocol, group naming, event publication, and —
critically — how a location can reach *some* recipients of a shared group but
not others. Read this before touching `backend/realtime/`,
`backend/passengers/lifecycle.py`'s `_publish`/`_broadcast_waiting_location`,
or `frontend/lib/services/realtime/`.

This is a presence-only protocol: there is no offer/acknowledge/pickup event
anymore — an earlier dispatch subsystem that had them was fully removed (see
`docs/CURRENT_STATE.md` "Major architectural change").

## Protocol: `ws://<host>/ws/v1/realtime/`

```jsonc
→ {"action":"auth","scheme":"bearer"|"guest","token":"..."}   // first frame, within WS_AUTH_TIMEOUT_SECONDS
← {"type":"auth_ok","role":"driver"|"passenger"}

→ {"action":"subscribe","topic":"passengers"}                  // driver; partition derived from the driver row
→ {"action":"subscribe","topic":"fleet","service_id":"…","direction":"a_to_b"}
→ {"action":"subscribe","topic":"my_requests"}                 // passenger
← {"type":"subscribed","topic":"...","service_id":"...","direction":"..."}
← {"type":"subscription_denied","topic":"...","code":"..."}
← {"type":"subscription_revoked","topic":"...","reason":"..."}

→ {"action":"unsubscribe","topic":"..."} / {"action":"ping"}  ← {"type":"pong"}

← {"type":"<event>","topic":"...","event_id","occurred_at","service_id","direction","data","reason"?}
```

Groups (`realtime/groups.py`): `service_<id>_<direction>` (passenger events,
topic `passengers`), `service_<id>_<direction>_fleet` (driver positions,
topic `fleet`), `guest_<id>` (one passenger's own events), `user_<id>` (one
driver's own targeted control channel — joined automatically on auth,
independent of topic subscriptions).

The `service_<id>` in every group name is what keeps service lines apart: a
client subscribed to one line's partition is never a member of another's, so
no event can cross between lines. Clients additionally drop any event whose
envelope `service_id` is not the selected line (`inScope` in
`django_passenger_repository.dart`), which also covers the moment between
switching lines and the old subscription actually closing.

Close codes: 4400 protocol error, 4401 auth failed/expired, 4408 auth
timeout. `RealtimeConsumer.send_json` (backend) swallows `Disconnected` from
a send racing a closing socket.

## The one rule that shapes this whole subsystem

**A `group_send` delivers the identical payload to every member.** You
cannot vary content per recipient within one group broadcast. This is why:

* The shared partition broadcast (`passengers_group`) for a WAITING request
  **always** carries `latitude: null, longitude: null` —
  `DriverViewRequestSerializer` is built with no `viewer_*` context for that
  call, which fails closed by design
  (`_location_visible` returns `False` when `viewer_driver_id` is absent).
* Every eligible in-area driver gets the real point via an **individual
  targeted event** to their own `user_<id>` group instead, via
  `passengers/lifecycle.py::_broadcast_waiting_location` — one
  `publish_event` call per driver returned by `_eligible_viewer_drivers`,
  each with its own `context={"viewer_driver_id": ..., "viewer_in_area": True}`.
  There is no further "assigned"/"holder" distinction: every eligible driver
  is treated identically.

Consequence: a single "أنا هون" or location refresh produces **two**
`passenger_added`/`passenger_updated` events on an eligible driver's socket —
one location-less (partition-wide), one location-bearing (targeted). This is
expected, not a bug; tests that assert on event sequence account for it
(`backend/tests/test_websocket.py`). The Flutter store's merge logic
(`PassengerRequest.withLocationPreservedFrom`) also guarantees a later
location-less update can never erase a location a driver legitimately
already has.

## Event catalogue

| Event | Recipient(s) | Payload |
|---|---|---|
| `passenger_added` / `passenger_updated` | partition (no location) **and** each eligible driver individually (with location) | full `DriverViewRequestSerializer` |
| `passenger_removed` | partition | minimal: `{id, status, updated_at}` only |
| `driver_updated` | fleet group, **only while the driver is inside the service area** | `DriverPublicSerializer` |
| `driver_removed` | fleet group (also fired instead of `driver_updated` when a driver leaves the area, reason `outside_area`) | `{id}` |

### "أنا جاي" (driver is coming)

A manual intent signal, **not** dispatch (no offer, timer, accept/decline,
ranking, pickup or ETA). One nullable relationship on the WAITING request:
`approaching_driver` / `approaching_at`; the request is still only
WAITING/CANCELLED/EXPIRED. It rides the existing `passenger_updated` event
(reasons `driver_approaching`, `approach_cancelled`, `service_ended`,
`driver_left_area`, ...), so `approaching_driver_id` / `approaching_at` are in
every passenger payload -- the passenger's own `my_requests` stream, the
partition-wide event, and each eligible driver's targeted event -- and no extra
fetch is needed. Passenger UI: "سائق جايك" + a "جايك" badge on that driver's
(normal, live) marker; claiming driver: "متجه إليه" + "إلغاء التوجه"; other
drivers: "سائق متجه إليه", no action. Endpoints (driver JWT):
`POST /api/v1/driver/requests/<id>/approach/` and `.../cancel-approach/`.

Server rules (`passengers/lifecycle.py::approach_request`): driver on shift with
fresh GPS and inside the service area; same service **and** direction as the
request (otherwise 404, no leakage); request WAITING and unexpired. **First
driver wins**: the driver row is locked, then the request row, so two racing
drivers serialize and the loser gets 409 `request_already_approached`
("هناك سائق آخر متجه لهذا الراكب"). **One passenger per driver**: 409
`driver_already_approaching`, backed by a partial unique index on
`approaching_driver` (waiting rows). Only the owner may cancel (403
`not_approaching_driver`). The claim is cleared -- with an immediate
`passenger_updated` -- when the passenger cancels or expires (it just ends with
the request), and via `_leave_partition` when the driver ends service, changes
partition, or is swept stale, and inside `publish_driver_updated` the moment a
driver leaves the area (no scheduler involved). End-service stays request-first
on the client; the extra server work is one indexed query in the same
transaction.

## Client contract

After every `subscribed` frame (first connect, reconnect, re-subscribe after
a revoke) fetch the authoritative REST snapshot, buffer events that arrive
mid-fetch, then apply deltas keyed by id
(`frontend/lib/services/realtime/snapshot_delta_sync.dart`). Events missed
while disconnected are **not** replayed.

Reconnect: exponential backoff with jitter (1 s → 30 s cap). One socket per
signed-in role; it closes 20 s after its last subscription is removed. No
polling anywhere — the only timers are local (expiry pruning, driver
staleness pruning, WS ping every 25 s, GPS heartbeat check every 15 s).

## Passenger presence heartbeat (5-minute grace period)

A WAITING request's `expires_at` is no longer a flat TTL set once at "أنا
هون" -- it is pushed forward by `settings.TRANSPORT["PASSENGER_STALE_TIMEOUT_
MINUTES"]` (5 by default) on every `wait_here` call **and** on every
heartbeat (`passengers.lifecycle.heartbeat`, `POST /api/v1/passenger/
request/<id>/heartbeat/`), which the passenger app sends every ~20-30 s
(`PassengerController._ensureHeartbeat`, `MapConstants.
passengerHeartbeatIntervalSeconds`) for as long as it is WAITING. This is the
same pattern driver liveness already used (`Driver.last_seen`, updated on
every location write, swept by `mark_stale_drivers_offline`): `expire_due_
requests` (the existing scheduler job, unchanged) still just reclaims rows
whose `expires_at` has passed -- what changed is that this now only happens
after a full grace period with **no heartbeat at all**, never merely because
the passenger has been waiting a long time while heartbeats keep arriving. A
heartbeat carries no location and is never broadcast over the realtime
channel (nothing observable to drivers changes); a 409 means the grace
period already elapsed server-side, and the client stops heartbeating and
reconciles via `CurrentRequestView` rather than retrying. See
`backend/tests/test_passenger_heartbeat.py`.

The passenger's own GPS watch is unrelated to this and is explicitly a
"meet me here", not continuous-tracking, feature: it stops the instant
"أنا هون" is confirmed (`PassengerController._stopGps`) and never restarts
for that presence, is never left running after a route switch or a
passenger→driver role switch (`_switchService`, `leaveForOtherRole`, both
of which also cancel any active request immediately -- no grace period), and
a restored-on-refresh active request resumes its heartbeat and stops any GPS
watch a concurrent permission check might have started. See
`docs/MAPS_AND_GEO.md` "Passenger pickup-location selection" and
`frontend/test/passenger_presence_lifecycle_test.dart`.

## Latency: explicit actions publish immediately, never on a timer

"أنا هون" / "إلغاء" / "ابدأ السيرفس" / "إنهاء السيرفس" and location updates
call `publish_event` (or `publish_revoke`) synchronously inside the same
domain-service transaction that writes the state change; `transaction.
on_commit` fires the actual `group_send` the instant that transaction
commits — never batched, delayed, or deferred to the scheduler or a GPS
heartbeat. The scheduler (`expire_due_requests`, `mark_stale_drivers_offline`)
exists only as a fallback for cases with no explicit action (app killed,
network lost) — normal cancel/end-service is never expected to rely on it.
Target: well under 1 s from a successful API response to a connected
client's marker updating in local development.

**Measured (2026-09-19, local dev server, warm):** start-service request ->
group_send done ~12-14 ms server-side, end-service ~8-11 ms (DB + polygon
check ~9 ms, Channels/Redis publish ~2 ms); the WebSocket event reaches a
connected client at essentially the same moment as the HTTP response
(~50-60 ms end to end from a Python probe). So the 1-2 s a tester saw was never
the publish path. The real sources found and removed:

* **Cold service polygon.** `services/geometry.py` builds it with PostGIS
  (buffer/union): 5-6 s. It used to be computed lazily and cached (then with a
  1 h TTL), so the first "ابدأ السيرفس" / "أنا هون" after an expiry, Redis flush,
  restart or service edit paid seconds -- and a background warm-up still left a
  ~12 s window after a restart. It is now a **persisted artifact** generated by
  `Service.save()` only when its inputs change, and read from the Service row at
  runtime (see `MAPS_AND_GEO.md`). Measured after restart + `FLUSHALL`: first
  `covers_point` 0.06 ms, first start-service 74 ms end to end (was ~5.4 s). No
  warm-up job, no scheduler dependency.
* **Fresh GPS fix per tap (client).** Start-service and "أنا هون" now reuse the
  latest fix from the running GPS stream when it is <= 2 min old (the existing
  last-known-position rule), and the driver dashboard requests one first fix
  when it opens. Only with no usable fix does a tap wait for a real one -- never
  a fake/default coordinate.
* **End-service waited on extra work (client).** It used to stop GPS and await
  a shift-report POST *before* sending end-service. Now the request goes first;
  GPS teardown and the informational report run after the server answers, and
  `_ending` blocks heartbeat writes racing it.

Debug-only timing: `LATENCY_LOGS=true` on the server plus
`--dart-define=DEV_LATENCY_LOGS=true` on the client; a client sends
`X-Action-Id`, the backend prints `[LATENCY][id]` request-received /
group_send-begin / group_send-done / handler-done, and the id rides the
realtime event so the receiving client prints ws-recv / keyed-store-updated /
emitted / frame-rendered. Off by default, no production behaviour.

On the Flutter side, `SnapshotDeltaSync` applies every delta directly to the
keyed store (`PassengerRequestStore` / `DriverFleetStore`) — a REST snapshot
is fetched only on the `subscribed` frame (initial connect / reconnect /
re-subscribe after revoke), never per event. Markers update or disappear
key-by-key; there is no full-list rebuild for one change.

## Tests

`backend/tests/test_websocket.py` (protocol, partitioning, targeted
delivery), `backend/tests/test_location_privacy.py` and `test_presence.py`
(who receives a location and when, out-of-area/out-of-partition behavior),
`backend/tests/test_realtime_latency.py` (explicit actions publish
immediately after commit, independent of the scheduler/heartbeat, scoped to
the correct group only). Frontend:
`frontend/test/realtime_latency_test.dart` (keyed store updates are applied
directly per delta; a single delta never triggers a snapshot reload).

## Cold-start GPS preparation (driver + passenger)

The first "ابدأ السيرفس" used to wait seconds for a cold high-accuracy
`getCurrentPosition` (the OS's cached position was only a post-failure
fallback, the warm-up ran serially behind the driver REST fetch, and the UI
gave no hint). Now `DriverController._hydrate` starts `_warmLocation` in
parallel with that fetch: permission -> GPS stream, the OS last-known position
(accepted only within the 2 min freshness rule) and one fresh fix requested at
once. `DriverSession.gpsReady` is true once a fresh-enough fix exists; until
then the button shows a disabled "جاري تحديد موقعك...", and after a failed
attempt (`gpsFailed`) Start is offered again. Start reuses the prepared fix
(no `getCurrent` on tap); with none it awaits the *same* in-flight request
(`_acquireFix`, deduped). A stale-timer refreshes an aged-out fix in the
background while off shift. Passenger `_ensureGpsWatch` uses the same
last-known + concurrent-fresh-fix strategy via `LocationService.getLastKnownFresh`.
`DEV_LATENCY_LOGS` also prints `[LATENCY][startup]` stages. Not yet measured on
a physical phone.

### GPS lifecycle is separate from service selection

The physical fix, its timestamp, `gpsReady` and the one OS location stream live
in `DeviceLocationSession` (`frontend/lib/providers/device_location_provider.dart`,
`deviceLocationProvider`), not in `DriverController`/`PassengerController`.
Choosing, clearing or re-choosing a line, ending a shift, and leaving a
dashboard never stop the stream or clear the fix; a real line change resets only
service state (realtime partition, markers, driver record). Re-selecting the
same line + direction reuses the known driver record so Start is available at
once. The stream and fix are stopped/cleared on logout (or provider disposal),
and the passenger's "أنا هون" stops the stream (battery) but keeps the fix.
`[GPS-LIFECYCLE]` debug logs trace watch-start/stop, fix-preserved/cleared,
service-change, same-service-noop and start-tap.
