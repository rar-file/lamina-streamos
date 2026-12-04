#!/usr/bin/env python3
"""testfeed.py: a fake update feed for CI test 9 (updates), on the runner; the VM reaches it as
http://10.0.2.2:PORT (QEMU user network).

usage: testfeed.py PORT LOG DIR_071 DIR_072 [LINK_KEY_FILE]
  DIR_071 / DIR_072: packages made by build_layer.sh pack (channel ci-test): a good v0.7.1 and a
  deliberately broken v0.7.2.

What it serves at /ci-test/manifest.json, by the version the laptop says it runs
(X-Lamina-Version):
  the very first request   a TAMPERED manifest (v0.7.9, someone else's edit: the signature does
                           not match), which the laptop must ignore
  below 0.7.1              v0.7.1 (good; it also offers a fresh Lamina Link key)
  0.7.1 and above          v0.7.2 (broken: its kiosk never starts; the laptop must go back)
"""
import hashlib, http.server, json, os, sys, threading

port, log_path, d071, d072 = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4]
link_key = open(sys.argv[5], "rb").read() if len(sys.argv) > 5 else None
lock = threading.Lock()
state = {"first": True, "last_sig": None}


def vkey(v):
    return tuple(int(x) for x in v.split(".") if x.isdigit())


def log(msg):
    with open(log_path, "a") as f:
        f.write(msg + "\n")
    print(msg, flush=True)


class H(http.server.BaseHTTPRequestHandler):
    def send(self, body, code=200):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        ver = self.headers.get("X-Lamina-Version", "?")
        path = self.path.split("?")[0]
        with lock:
            if path == "/ci-test/manifest.json":
                pick = d071 if vkey(ver) < (0, 7, 1) else d072
                body = open(os.path.join(pick, "manifest.json"), "rb").read()
                sig = open(os.path.join(pick, "manifest.json.sig"), "rb").read()
                if state["first"]:
                    state["first"] = False
                    m = json.loads(body)
                    m["version"] = "0.7.9"
                    body = (json.dumps(m, indent=1) + "\n").encode()
                    log(f"manifest -> laptop v{ver}: TAMPERED (v0.7.9, signature of v0.7.1)")
                else:
                    log(f"manifest -> laptop v{ver}: v{json.loads(body)['version']}")
                state["last_sig"] = sig
                return self.send(body)
            if path == "/ci-test/manifest.json.sig":
                return self.send(state["last_sig"] or b"", 200 if state["last_sig"] else 404)
            if path == "/ci-test/link.key" and link_key:
                log(f"link.key -> laptop v{ver}")
                return self.send(link_key)
            for d in (d071, d072):
                f = os.path.join(d, os.path.basename(path))
                if path.startswith("/ci-test/layer-") and os.path.isfile(f):
                    data = open(f, "rb").read()
                    log(f"{os.path.basename(f)} -> laptop v{ver} ({len(data)} bytes, sha256 {hashlib.sha256(data).hexdigest()[:12]})")
                    return self.send(data)
        log(f"404 {path} (laptop v{ver})")
        self.send(b"", 404)

    def log_message(self, *a):
        pass


http.server.ThreadingHTTPServer(("0.0.0.0", port), H).serve_forever()
