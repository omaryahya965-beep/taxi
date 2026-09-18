# Realtime

Owns: the WebSocket protocol, group naming, event publication, and —
critically — how a location can reach *some* recipients of a shared group but
not others. Read this before touching `backend/realtime/`,
`backend/passengers/lifecycle.py`'s `_publish`/`_broadcast_waiting_location`,
or `frontend/lib/services/realtime/`.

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
a send racing a closing socket — this used to surface as an unhandled
exception and tear the consumer down; see `CURRENT_STATE.md` history.

## The one rule that shapes this whole subsystem

**A `group_send` delivers the identical payload to every member.** You
cannot vary content per recipient within one group broadcast. This is why:

* The shared partition broadcast (`passengers_group`) for a WAITING request
  **always** carries `latitude: null, longitude: null` —
  `DriverViewRequestSerializer` is built with no `viewer_*` context for that
  call, which fails closed by design
  (`_location_visible` returns `False` when `viewer_driver_id` is absent).
* Anyone who *should* see the real point gets it via an **individual
  targeted event** to their own `user_<id>` group instead:
  - the offer holder, via `dispatch/service.py::_notify_driver` (event
    `passenger_offer`/`passenger_offer_expired`/`passenger_offer_revoked`)
  - every eligible in-area driver (holder or not), via
    `passengers/lifecycle.py::_broadcast_waiting_location` — one
    `publish_event` call per driver returned by `_eligible_viewer_drivers`,
    each with its own `context={"viewer_driver_id": ..., "viewer_in_area": True}`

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
| `passenger_acknowledged` | partition (no location — the holder already has it) | full serializer |
| `passenger_removed` / `passenger_picked_up` | partition | minimal: `{id, status, updated_at}` only |
| `passenger_offer` | offer holder only (`user_<id>`) | offer fields + full request incl. location |
| `passenger_offer_expired` / `passenger_offer_revoked` | previous holder only | offer fields, no request |
| `searching_driver` | the waiting passenger (`guest_<id>`) | `{id, status, attempt|no_candidates}` |
| `driver_updated` | fleet group, **only while the driver is inside the service area** | `DriverPublicSerializer` |
| `driver_removed` | fleet group (also fired instead of `driver_updated` when a driver leaves the area, reason `outside_area`) | `{id}` |

## Client contract

After every `subscribed` frame (first connect, reconnect, re-subscribe after
a revoke) fetch the authoritative REST snapshot, buffer events that arrive
mid-fetch, then apply deltas keyed by id
(`frontend/lib/services/realtime/snapshot_delta_sync.dart`). Events missed
while disconnected are **not** replayed — this is why the driver-offer
stream (`django_driver_repository.dart::watchOffer`) re-reads
`GET /api/v1/driver/offer/` on every `subscribed` frame, not just once at
startup; without that, an offer created while a socket was briefly down was
silently lost until it timed out (see `CURRENT_STATE.md`).

Reconnect: exponential backoff with jitter (1 s → 30 s cap). One socket per
signed-in role; it closes 20 s after its last subscription is removed. No
polling anywhere — the only timers are local (expiry pruning, driver
staleness pruning, WS ping every 25 s, GPS heartbeat check every 15 s).

## Tests

`backend/tests/test_websocket.py` (protocol, partitioning, targeted
delivery), `backend/tests/test_location_privacy.py` and
`test_passenger_visibility.py` (who receives a location and when),
`frontend/test/dispatch/offer_resync_test.dart` (offer snapshot re-sync on
reconnect).
