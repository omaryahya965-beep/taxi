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
