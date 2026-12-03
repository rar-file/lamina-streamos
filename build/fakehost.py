#!/usr/bin/env python3
"""fakehost.py: answers /serverinfo like a Sunshine PC on :47989, so a CI test boot can reach
the pairing step (PIN on screen) without a real PC. Pairing itself will fail, which is expected.

Also accepts the client's 5-second stats report (POST /lamina-stats on :47901) and appends each
body to the file given as the first argument (default out/test/stats-posts.jsonl)."""
import http.server, json, sys, threading

POSTS = sys.argv[1] if len(sys.argv) > 1 else "out/test/stats-posts.jsonl"

XML = ("<?xml version=\"1.0\" encoding=\"utf-8\"?><root status_code=\"200\"><hostname>CI test PC</hostname>"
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


threading.Thread(target=http.server.ThreadingHTTPServer(("127.0.0.1", 47901), Stats).serve_forever, daemon=True).start()
http.server.ThreadingHTTPServer(("127.0.0.1", 47989), H).serve_forever()
