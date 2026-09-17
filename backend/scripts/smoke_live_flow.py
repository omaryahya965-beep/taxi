"""End-to-end smoke test against a *running* backend (REST + WebSockets + Redis).

Simulates one passenger and two drivers through the full lifecycle and checks
that every server event arrives. It does not replace the on-device test
(Passenger Android + Driver Chrome), but proves the server side end to end.

    python scripts/smoke_live_flow.py --base http://localhost:8000 \
        --driver driver1@example.com --driver2 driver2@example.com --password Driver-dev-2026
"""

import argparse
import asyncio
import json
import sys
import time
import uuid

import requests
import websockets

DIRECTION = "a_to_b"
PICKUP = (31.9051234567891, 35.1981234567891)


class Failure(Exception):
    pass


def check(condition, message):
    if not condition:
        raise Failure(message)
    print(f"  ok  {message}")


class Api:
    def __init__(self, base):
        self.base = base.rstrip("/")
        self.session = requests.Session()
        self.auth = None

    def call(self, method, path, **kwargs):
        headers = kwargs.pop("headers", {})
        if self.auth:
            headers["Authorization"] = self.auth
        response = self.session.request(method, self.base + path, headers=headers, timeout=10, **kwargs)
        body = response.json() if response.content else None
        return response.status_code, body


async def ws_open(base, scheme, token, *subscriptions):
    url = base.replace("http", "ws", 1).rstrip("/") + "/ws/v1/realtime/"
    ws = await websockets.connect(url, open_timeout=5)
    await ws.send(json.dumps({"action": "auth", "scheme": scheme, "token": token}))
    reply = json.loads(await asyncio.wait_for(ws.recv(), 5))
    check(reply["type"] == "auth_ok", f"websocket auth ({scheme})")
    for sub in subscriptions:
        await ws.send(json.dumps({"action": "subscribe", **sub}))
        reply = json.loads(await asyncio.wait_for(ws.recv(), 5))
        check(reply["type"] == "subscribed", f"subscribed to {sub['topic']}")
    return ws


async def expect(ws, event_type, request_id=None, timeout=3.0):
    started = time.monotonic()
    deadline = started + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise Failure(f"timed out waiting for {event_type}")
        msg = json.loads(await asyncio.wait_for(ws.recv(), remaining))
        if msg.get("type") == event_type and (request_id is None or msg.get("data", {}).get("id") == request_id):
            print(f"  ok  received {event_type} in {(time.monotonic() - started) * 1000:.0f} ms")
            return msg


async def main(args):
    driver, driver2, passenger = Api(args.base), Api(args.base), Api(args.base)

    status, health = driver.call("GET", "/api/health/")
    check(status == 200, f"health ok (PostGIS {health['postgis']})")

    status, services = driver.call("GET", "/api/v1/services/")
    service = services["results"][0]
    service_id = service["id"]
    check(bool(service_id), f"service '{service['name_ar']}'")

    print("1-3. driver login + start service")
    for api, email in ((driver, args.driver), (driver2, args.driver2)):
        status, body = api.call("POST", "/api/auth/driver/login/", json={"email": email, "password": args.password})
        check(status == 200, f"login {email}")
        api.auth = f"Bearer {body['access']}"
        api.tokens = body
        status, body = api.call(
            "POST",
            "/api/v1/driver/start-service/",
            json={"service_id": service_id, "direction": DIRECTION, "latitude": 31.9054637, "longitude": 35.2018951},
        )
        check(status == 200 and body["status"] in ("online", "busy"), f"start service {email}")

    driver_ws = await ws_open(args.base, "bearer", driver.tokens["access"], {"topic": "passengers"})
    status, snap = driver.call("GET", "/api/v1/driver/passengers/")
    before = len(snap["results"])
    print(f"     driver snapshot count before: {before}")

    print("4-5. passenger guest session")
    installation = str(uuid.uuid4())
    status, session = passenger.call("POST", "/api/v1/passenger/session/", json={"installation_id": installation})
    check(status == 201, "guest session created")
    passenger.auth = f"Guest {session['guest_token']}"
    passenger_ws = await ws_open(
        args.base,
        "guest",
        session["guest_token"],
        {"topic": "my_requests"},
        {"topic": "fleet", "service_id": service_id, "direction": DIRECTION},
    )

    print("6-8. أنا هون → driver sees it")
    status, req = passenger.call(
        "POST",
        "/api/v1/passenger/wait-here/",
        json={"service_id": service_id, "direction": DIRECTION, "latitude": PICKUP[0], "longitude": PICKUP[1]},
    )
    check(status == 201 and req["status"] == "waiting", "wait-here created")
    check(req["latitude"] == PICKUP[0] and req["longitude"] == PICKUP[1], "exact coordinates round-trip")
    added = await expect(driver_ws, "passenger_added", req["id"])
    # Privacy: the partition-wide broadcast never carries an exact point --
    # only the driver dispatch actually offers the passenger to sees it, over
    # their own targeted event. driver and driver2 start at identical
    # coordinates, so either could legitimately win the offer.
    check(added["data"]["latitude"] is None, "partition broadcast withholds the pickup point")
    # driver and driver2 start at identical coordinates, so either could
    # legitimately win the offer; find whichever one actually holds it.
    status_a, offer_a_check = driver.call("GET", "/api/v1/driver/offer/")
    status_b, offer_b_check = driver2.call("GET", "/api/v1/driver/offer/")
    holder_check = offer_a_check if offer_a_check.get("offer") else offer_b_check
    other_check = offer_b_check if holder_check is offer_a_check else offer_a_check
    check(status_a == 200 and status_b == 200 and holder_check["offer"] is not None,
          "exactly one driver holds the offer")
    check(holder_check["request"]["latitude"] == PICKUP[0],
          "REST offer endpoint reveals the exact point to its holder")
    other_offer = other_check.get("offer")
    check(other_offer is None or other_offer["request_id"] != req["id"],
          "the other driver does not hold this passenger's offer")
    status, snap = driver.call("GET", "/api/v1/driver/passengers/")
    check(len(snap["results"]) == before + 1, f"driver count {before} -> {before + 1}")
    status, again = passenger.call(
        "POST",
        "/api/v1/passenger/wait-here/",
        json={"service_id": service_id, "direction": DIRECTION, "latitude": PICKUP[0], "longitude": PICKUP[1]},
    )
    check(status == 200 and again["id"] == req["id"], "wait-here idempotent")
    await expect(driver_ws, "passenger_updated", req["id"])

    print("direction isolation: an opposite-direction request never reaches this driver")
    other = Api(args.base)
    status, other_session = other.call("POST", "/api/v1/passenger/session/", json={"installation_id": str(uuid.uuid4())})
    other.auth = f"Guest {other_session['guest_token']}"
    status, opposite = other.call(
        "POST",
        "/api/v1/passenger/wait-here/",
        json={"service_id": service_id, "direction": "b_to_a", "latitude": PICKUP[0], "longitude": PICKUP[1]},
    )
    check(status == 201, "opposite-direction request created")
    try:
        leaked = json.loads(await asyncio.wait_for(driver_ws.recv(), 1.5))
        raise Failure(f"driver received an event from the other direction: {leaked.get('type')}")
    except asyncio.TimeoutError:
        print("  ok  no event delivered across directions")
    status, snap = driver.call("GET", "/api/v1/driver/passengers/")
    check(all(r["id"] != opposite["id"] for r in snap["results"]), "opposite-direction request absent from snapshot")
    other.call("POST", f"/api/v1/passenger/request/{opposite['id']}/cancel/")

    print("9-10. أنا جاي → only the driver dispatch offered the passenger to can accept")
    # Dispatch picks who may accept, so the script follows the offer rather
    # than assuming a particular driver won.
    status, offer_a = driver.call("GET", "/api/v1/driver/offer/")
    check(status == 200, "offer endpoint")
    status, offer_b = driver2.call("GET", "/api/v1/driver/offer/")
    check(status == 200, "offer endpoint (second driver)")
    holders = [(d, o) for d, o in ((driver, offer_a), (driver2, offer_b))
               if o.get("offer") and o["offer"]["request_id"] == req["id"]]
    check(len(holders) == 1, f"exactly one driver holds the offer ({len(holders)})")
    chosen, offer = holders[0]
    other = driver2 if chosen is driver else driver
    print(f"     offered: eta={offer['offer']['eta_seconds']}s "
          f"distance={offer['offer']['distance_m']}m via {offer['offer']['ranking_source']}")

    status, conflict = other.call("POST", f"/api/v1/driver/passengers/{req['id']}/acknowledge/")
    check(status == 409 and conflict["error"]["code"] == "not_offered", "un-offered driver is refused")

    status, ack = chosen.call("POST", f"/api/v1/driver/passengers/{req['id']}/acknowledge/")
    check(status == 200 and ack["status"] == "acknowledged", "acknowledge")
    acked = await expect(passenger_ws, "passenger_acknowledged", req["id"])
    check(acked["data"]["acknowledged_driver"]["vehicle_number"] != "", "passenger sees driver vehicle")
    status, conflict = other.call("POST", f"/api/v1/driver/passengers/{req['id']}/acknowledge/")
    check(status == 409 and conflict["error"]["code"] in ("already_acknowledged", "not_offered"),
          "second driver conflict")
    # The rest of the flow belongs to whichever driver actually won.
    driver, driver2 = chosen, other

    print("pickup navigation: driver route, passenger ETA, authorization")
    status, nav = driver.call("GET", f"/api/v1/navigation/pickup-route/?request_id={req['id']}")
    if status == 503:
        print("  !!  OSRM unreachable from this machine: routing_unavailable returned (request state unaffected)")
    else:
        check(status == 200 and nav["distance_m"] > 0 and len(nav["geometry"]["coordinates"]) >= 2,
              f"driver pickup route {nav.get('distance_m')} m / {nav.get('duration_s')} s")
        status, eta = passenger.call("GET", f"/api/v1/navigation/pickup-route/?request_id={req['id']}")
        check(status == 200 and eta["duration_s"] == nav["duration_s"], "passenger ETA uses the same route")
    status, denied = driver2.call("GET", f"/api/v1/navigation/pickup-route/?request_id={req['id']}")
    check(status == 403 and denied["error"]["code"] == "not_request_driver", "other driver cannot read pickup route")
    status, body = passenger.call("GET", f"/api/v1/passenger/request/current/?service_id={service_id}")
    check(body["request"]["status"] == "acknowledged", "request still acknowledged after routing calls")

    print("12. passenger restart restores acknowledged state")
    restored = Api(args.base)
    status, body = restored.call(
        "POST", "/api/v1/passenger/session/", json={"installation_id": installation, "guest_token": session["guest_token"]}
    )
    check(status == 200 and body["guest_id"] == session["guest_id"], "same guest identity after restart")
    restored.auth = f"Guest {body['guest_token']}"
    status, current = restored.call("GET", f"/api/v1/passenger/request/current/?service_id={service_id}")
    check(current["request"]["id"] == req["id"] and current["request"]["status"] == "acknowledged", "active request restored")

    print("11a. تم الالتقاط removes marker")
    status, picked = driver.call("POST", f"/api/v1/driver/passengers/{req['id']}/pickup/")
    check(status == 200 and picked["status"] == "picked_up", "pickup")
    await expect(driver_ws, "passenger_picked_up", req["id"])
    await expect(passenger_ws, "passenger_picked_up", req["id"])
    status, snap = driver.call("GET", "/api/v1/driver/passengers/")
    check(all(r["id"] != req["id"] for r in snap["results"]), "picked-up request gone from snapshot")
    status, gone = driver.call("GET", f"/api/v1/navigation/pickup-route/?request_id={req['id']}")
    check(status in (404, 409), "no pickup route after pickup")

    print("11b. passenger cancel removes marker (server broadcast)")
    status, req2 = passenger.call(
        "POST",
        "/api/v1/passenger/wait-here/",
        json={"service_id": service_id, "direction": DIRECTION, "latitude": PICKUP[0], "longitude": PICKUP[1]},
    )
    await expect(driver_ws, "passenger_added", req2["id"])
    status, cancelled = passenger.call("POST", f"/api/v1/passenger/request/{req2['id']}/cancel/")
    check(status == 200 and cancelled["status"] == "cancelled", "cancel")
    removed = await expect(driver_ws, "passenger_removed", req2["id"])
    check(removed["reason"] == "cancelled", "removal reason = cancelled")
    check(set(removed["data"]) == {"id", "status", "updated_at"}, "removal payload is minimal")

    print("13. disconnect → missed event → reconnect → snapshot resync")
    await driver_ws.close()
    status, req3 = passenger.call(
        "POST",
        "/api/v1/passenger/wait-here/",
        json={"service_id": service_id, "direction": DIRECTION, "latitude": PICKUP[0], "longitude": PICKUP[1]},
    )
    driver_ws = await ws_open(args.base, "bearer", driver.tokens["access"], {"topic": "passengers"})
    status, snap = driver.call("GET", "/api/v1/driver/passengers/")
    check(any(r["id"] == req3["id"] for r in snap["results"]), "snapshot after reconnect contains request made while offline")
    passenger.call("POST", f"/api/v1/passenger/request/{req3['id']}/cancel/")
    await expect(driver_ws, "passenger_removed", req3["id"])

    print("end service revokes subscription")
    driver.call("POST", "/api/v1/driver/end-service/")
    revoked = await expect(driver_ws, "subscription_revoked")
    check(revoked["reason"] == "service_ended", "revoked on end-service")
    driver2.call("POST", "/api/v1/driver/end-service/")

    await driver_ws.close()
    await passenger_ws.close()
    print("\nALL LIVE CHECKS PASSED")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--base", default="http://localhost:8000")
    parser.add_argument("--driver", required=True)
    parser.add_argument("--driver2", required=True)
    parser.add_argument("--password", required=True)
    try:
        asyncio.run(main(parser.parse_args()))
    except Failure as exc:
        print(f"\nFAILED: {exc}")
        sys.exit(1)
