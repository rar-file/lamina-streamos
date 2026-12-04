#!/usr/bin/env python3
"""sunshine_health.py OUT: every 2 s, how long the runner's Sunshine takes to answer on its HTTP
(47989) and HTTPS (47984) ports, straight on 127.0.0.1 (not through Lamina Link). Tells a stuck
Sunshine from a stuck path. One line per check: time, http ms, https ms (or the error)."""
import socket, ssl, sys, time

ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE


def check(port, tls):
    t = time.monotonic()
    try:
        s = socket.create_connection(("127.0.0.1", port), timeout=5)
        if tls:
            s = ctx.wrap_socket(s)
        s.sendall(b"GET /serverinfo HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        s.settimeout(5)
        s.recv(64)
        s.close()
        return f"{(time.monotonic() - t) * 1000:.0f}"
    except Exception as e:  # noqa: BLE001
        return f"{type(e).__name__}@{(time.monotonic() - t) * 1000:.0f}"


with open(sys.argv[1], "a") as f:
    while True:
        f.write(f"{time.strftime('%H:%M:%S')} http={check(47989, False)} https={check(47984, True)}\n")
        f.flush()
        time.sleep(2)
