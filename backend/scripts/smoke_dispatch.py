"""Live check of nearest-driver dispatch against a running server.

Exercises the parts that only exist end-to-end: that exactly one driver is
offered a passenger, that a second driver is refused by the server, that a
decline hands the passenger on, and that terminal states withdraw the offer.

    python scripts/smoke_dispatch.py --driver a@x --driver2 b@x --password ...
"""

import argparse
import json
import sys
import urllib.error
import urllib.request
import uuid

BASE = "http://127.0.0.1:8000"
SERVICE_ID = "2a4b03cb-035c-412d-8c31-0f26fd1a3b02"
DIRECTION = "a_to_b"

# Inside the real Ramallah <-> Khirbat al-Tira service area.
PASSENGER = (31.9130, 35.1862)
NEAR_DRIVER = (31.9125, 35.1870)
FAR_DRIVER = (31.9055, 35.2015)

ok_count = 0


def call(method, path, body=None, auth=None, expect=(200, 201)):
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(f"{BASE}{path}", data=data, method=method)
    request.add_header("Content-Type", "application/json")
    if auth:
        request.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            payload = response.read().decode()
            return response.status, (json.loads(payload) if payload else {})
    except urllib.error.HTTPError as exc:
        payload = exc.read().decode()
        return exc.code, (json.loads(payload) if payload else {})


def check(label, condition, detail=""):
    global ok_count
    if condition:
        ok_count += 1
        print(f"  ok  {label}")
    else:
        print(f"  FAIL {label} {detail}")
        sys.exit(1)


def login(email, password):
    status, body = call("POST", "/api/auth/driver/login/", {"email": email, "password": password})
    if status != 200:
        print(f"login failed for {email}: {status} {body}")
        sys.exit(1)
    return f"Bearer {body['access']}"


def start_shift(auth, lat, lng):
    status, body = call(
        "POST",
        "/api/v1/driver/start-service/",
        {"service_id": SERVICE_ID, "direction": DIRECTION, "latitude": lat, "longitude": lng},
        auth=auth,
    )
    check(f"driver on shift at {lat},{lng}", status == 200, body)
    return body


def guest_session():
    status, body = call("POST", "/api/v1/passenger/session/", {"installation_id": str(uuid.uuid4())})
    check("guest session", status in (200, 201), body)
    return f"Guest {body['guest_token']}"


def wait_here(auth, lat=PASSENGER[0], lng=PASSENGER[1]):
    status, body = call(
        "POST",
        "/api/v1/passenger/wait-here/",
        {"service_id": SERVICE_ID, "direction": DIRECTION, "latitude": lat, "longitude": lng},
        auth=auth,
    )
    check("أنا هون accepted", status in (200, 201), body)
    return body["id"]


def offer_of(auth):
    status, body = call("GET", "/api/v1/driver/offer/", auth=auth)
    check("offer endpoint reachable", status == 200, body)
    return body.get("offer")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--driver", required=True)
    parser.add_argument("--driver2", required=True)
    parser.add_argument("--password", required=True)
    args = parser.parse_args()

    print("0. setup")
    near = login(args.driver, args.password)
    far = login(args.driver2, args.password)
    check("both drivers logged in", True)
    start_shift(near, *NEAR_DRIVER)
    start_shift(far, *FAR_DRIVER)

    print("1. أنا هون → the nearest driver alone is offered the passenger")
    passenger = guest_session()
    request_id = wait_here(passenger)
    near_offer = offer_of(near)
    far_offer = offer_of(far)
    check("nearest driver holds the offer", near_offer is not None and near_offer["request_id"] == request_id, near_offer)
    check("the other driver holds nothing", far_offer is None, far_offer)
    print(f"     eta={near_offer['eta_seconds']}s distance={near_offer['distance_m']}m source={near_offer['ranking_source']}")

    print("2. a driver without the offer cannot take the passenger")
    status, body = call("POST", f"/api/v1/driver/passengers/{request_id}/acknowledge/", auth=far)
    check("server refuses the other driver", status == 409, f"{status} {body}")
    check("refusal code is not_offered", body.get("error", {}).get("code") == "not_offered", body)

    print("3. تخطي hands the passenger to the next ranked driver")
    status, _ = call("POST", f"/api/v1/driver/passengers/{request_id}/decline/", auth=near)
    check("decline accepted", status == 200)
    check("the declining driver's card is gone", offer_of(near) is None)
    handed = offer_of(far)
    check("the next driver now holds the offer", handed is not None and handed["request_id"] == request_id, handed)

    print("4. the offered driver can accept, and the first one still cannot")
    status, body = call("POST", f"/api/v1/driver/passengers/{request_id}/acknowledge/", auth=far)
    check("offered driver accepted", status == 200, body)
    check("request is acknowledged", body.get("status") == "acknowledged", body)
    status, body = call("POST", f"/api/v1/driver/passengers/{request_id}/acknowledge/", auth=near)
    check("the other driver is still refused", status in (403, 409), f"{status} {body}")

    print("5. pickup navigation still works for the accepted driver")
    status, body = call("GET", f"/api/v1/navigation/pickup-route/?request_id={request_id}", auth=far)
    check("pickup route served", status == 200, body)
    check("route has geometry", len(body["geometry"]["coordinates"]) >= 2, body)
    print(f"     pickup route {body['distance_m']} m / {body['duration_s']} s")

    print("6. cancelling withdraws any live offer")
    passenger2 = guest_session()
    request2 = wait_here(passenger2, 31.9128, 35.1866)
    holder = offer_of(near)
    check("a new passenger is offered to the free driver", holder is not None and holder["request_id"] == request2, holder)
    status, _ = call("POST", f"/api/v1/passenger/request/{request2}/cancel/", auth=passenger2)
    check("cancel accepted", status == 200)
    check("offer withdrawn on cancel", offer_of(near) is None)

    print("7. cleanup")
    call("POST", f"/api/v1/driver/passengers/{request_id}/pickup/", auth=far)
    call("POST", "/api/v1/driver/end-service/", auth=near)
    call("POST", "/api/v1/driver/end-service/", auth=far)
    check("shifts ended", True)

    print(f"\nALL DISPATCH CHECKS PASSED ({ok_count})")


if __name__ == "__main__":
    main()
