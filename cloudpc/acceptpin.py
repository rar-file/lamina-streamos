#!/usr/bin/env python3
"""acceptpin.py: TEST RUNS ONLY. Accept pairings that arrive with a known PIN, through Sunshine's own
local API (https://127.0.0.1:47990, user "lamina", password $SUN_PASS), like a person typing the PIN.
A real PC pairs by copying the pattern (Lamina Host). Env: PIN, SUN_PASS, WAIT (seconds; 0 = forever)."""
import base64, json, os, ssl, sys, time, urllib.error, urllib.request

ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE   # 127.0.0.1 only
auth = "Basic " + base64.b64encode(("lamina:" + os.environ["SUN_PASS"]).encode()).decode()
wait = int(os.environ.get("WAIT", "0"))


def call(method, path, body=None):
    req = urllib.request.Request("https://127.0.0.1:47990" + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": auth, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, context=ctx, timeout=10) as r:
        return json.loads(r.read() or b"{}")


t0, accepted = time.time(), 0
while not wait or time.time() - t0 < wait:
    try:
        try:
            pend = call("GET", "/api/pin").get("pairings") or []
        except urllib.error.HTTPError as e:
            pend = None if e.code in (404, 405) else []
        if pend is None:                                   # an older Sunshine: just the PIN
            res = call("POST", "/api/pin", {"pin": os.environ["PIN"], "name": "lamina-test"})
        elif pend:
            res = call("POST", "/api/pin", {"pairing_id": pend[0]["id"], "pin": os.environ["PIN"], "name": "lamina-test"})
        else:
            res = {}
        if res.get("status") in (True, "true"):
            accepted += 1
            print(f"acceptpin: pairing {accepted} accepted after {time.time() - t0:.0f} s", flush=True)
            time.sleep(5)
    except Exception as e:  # noqa: BLE001
        print("acceptpin: sunshine api:", type(e).__name__, e, flush=True)
        time.sleep(2)
    time.sleep(1)
sys.exit(0 if accepted else 1)
