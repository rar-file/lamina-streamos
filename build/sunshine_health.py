#!/usr/bin/env python3
"""sunshine_health.py OUT [STACKS]: every 2 s, how long the runner's Sunshine takes to answer on its
HTTP (47989) and HTTPS (47984) ports, straight on 127.0.0.1 (not through Lamina Link). Tells a stuck
Sunshine from a stuck path. One line per check: time, http ms, https ms (or the error).
STACKS: when HTTPS has timed out twice in a row, every Sunshine thread's stack (gdb), so the stuck
thread shows what it waits on (at most 3 times; function names only, no arguments or values)."""
import socket, ssl, subprocess, sys, time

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


def stacks(path):
    pid = subprocess.run(["pgrep", "-n", "-x", "sunshine"], capture_output=True, text=True).stdout.strip()
    if not pid:
        return
    try:
        r = subprocess.run(["sudo", "-n", "gdb", "-p", pid, "-batch",
                            "-ex", "set print frame-arguments none", "-ex", "set print entry-values no",
                            "-ex", "info threads", "-ex", "thread apply all bt 25"],
                           capture_output=True, text=True, timeout=180)
        out = r.stdout + r.stderr[-2000:]
    except Exception as e:  # noqa: BLE001
        out = f"gdb failed: {e}"
    with open(path, "a") as g:
        g.write(f"===== {time.strftime('%H:%M:%S')} Sunshine pid {pid}: HTTPS timed out twice in a row\n{out}\n")


fails = dumps = 0
with open(sys.argv[1], "a") as f:
    while True:
        h, s = check(47989, False), check(47984, True)
        f.write(f"{time.strftime('%H:%M:%S')} http={h} https={s}\n")
        f.flush()
        fails = fails + 1 if s.startswith("TimeoutError") else 0
        if fails == 2 and dumps < 3 and len(sys.argv) > 2:
            dumps += 1
            stacks(sys.argv[2])
        time.sleep(2)
