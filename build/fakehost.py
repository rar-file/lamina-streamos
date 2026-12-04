#!/usr/bin/env python3
"""fakehost.py: answers /serverinfo like a Sunshine PC on :47989, so a CI test boot can reach
the pairing step (PIN on screen) without a real PC. Pairing itself will fail, which is expected.

Also accepts the client's 5-second stats report (POST /lamina-stats on :47901) and appends each
body to the file given as the first argument (default out/test/stats-posts.jsonl).

With --pair DIR it is also a fake Lamina Host (POST /v1/pair on :47903, copy the pattern): it waits
for DIR/pattern.txt, which the test harness writes after reading the pattern off the Lamina's
screenshot, checks it against the request's commitment exactly like lamina-hostlink does
(SHA-256 of "lamina-pair-v1|nonce|pattern|fingerprint") and answers allowed or denied. The PIN is
never written anywhere."""
import hashlib, http.server, json, os, sys, threading, time

POSTS = sys.argv[1] if len(sys.argv) > 1 and not sys.argv[1].startswith("--") else "out/test/stats-posts.jsonl"
PAIR_DIR = sys.argv[sys.argv.index("--pair") + 1] if "--pair" in sys.argv else None
# --name NAME: the PC's name in /serverinfo; --port-offset N: every port + N (a second fake PC)
NAME = sys.argv[sys.argv.index("--name") + 1] if "--name" in sys.argv else "CI test PC"
OFF = int(sys.argv[sys.argv.index("--port-offset") + 1]) if "--port-offset" in sys.argv else 0

XML = ("<?xml version=\"1.0\" encoding=\"utf-8\"?><root status_code=\"200\"><hostname>" + NAME + "</hostname>"
       "<appversion>7.1.431.-1</appversion><GfeVersion>3.23.0.74</GfeVersion>"
       "<uniqueid>00000000-0000-0000-0000-000000000000</uniqueid><HttpsPort>47984</HttpsPort>"
       "<ExternalPort>47989</ExternalPort><mac>00:00:00:00:00:00</mac><LocalIP>10.0.2.2</LocalIP>"
       "<ServerCodecModeSupport>1</ServerCodecModeSupport><PairStatus>0</PairStatus><currentgame>0</currentgame>"
       "<state>SUNSHINE_SERVER_FREE</state></root>")


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = XML.encode() if self.path.startswith("/serverinfo") else b"<root status_code=\"404\"/>"
        self.send_response(200); self.send_header("Content-Type", "application/xml")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def log_message(self, fmt, *args):
        print("fakehost:", self.path, flush=True)


class Stats(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(min(n, 8192))
        ok = self.path == "/lamina-stats"
        try:
            json.loads(body)
        except ValueError:
            ok = False
        if ok:
            with open(POSTS, "ab") as f:
                f.write(body.strip() + b"\n")
        self.send_response(204 if ok else 400); self.end_headers()

    def log_message(self, fmt, *args):
        print("fakehost stats:", self.path, flush=True)


class Pair(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        try:
            req = json.loads(self.rfile.read(min(n, 4096)))
        except ValueError:
            req = {}
        need = ("fingerprint", "nonce", "commitment", "pin")
        if self.path != "/v1/pair" or not all(isinstance(req.get(k), str) for k in need):
            return self.answer(400, {"result": "error"})
        print("fake Lamina Host: pairing request; waiting for the pattern read off the screen", flush=True)
        path, t0 = os.path.join(PAIR_DIR, "pattern.txt"), time.time()
        while not os.path.exists(path) and time.time() - t0 < 120:
            time.sleep(0.2)
        try:
            pattern = open(path).read().strip()
            os.remove(path)
        except OSError:
            return self.answer(200, {"result": "timeout"})
        want = hashlib.sha256(f"lamina-pair-v1|{req['nonce']}|{pattern}|{req['fingerprint']}".encode()).hexdigest()
        ok = want == req["commitment"]
        print(f"fake Lamina Host: pattern {'matches' if ok else 'does NOT match'} the commitment", flush=True)
        with open(os.path.join(PAIR_DIR, "pair-results.txt"), "a") as f:
            f.write(("allowed" if ok else "denied") + "\n")
        self.answer(200, {"result": "allowed" if ok else "denied"})

    def answer(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass


def serve(port, handler, background=True):
    try:
        srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), handler)
    except OSError as e:                          # e.g. an earlier fake PC still holds the port
        print(f"fakehost: port {port}: {e}", flush=True)
        return
    if background:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    else:
        srv.serve_forever()


serve(47901 + OFF, Stats)
if PAIR_DIR:
    serve(47903 + OFF, Pair)
serve(47989 + OFF, H, background=False)
while PAIR_DIR:                                   # the Lamina Host part alone also keeps us running
    time.sleep(3600)
