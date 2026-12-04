#!/usr/bin/env python3
"""watchdog.py: Sunshine's HTTPS port (47984) must answer, or no Lamina can connect, pair or resume.

Every 5 s a TLS handshake on 127.0.0.1. After 3 timeouts in a row (15 s) Sunshine is restarted, but
never while a stream is running: its HTTPS stalling during a stream does not hurt the stream, and a
restart would end it (seen on the first cloud PC stream, 4 Dec 2026). A stream is running while
this container sends more than 50 UDP packets a second (the video). Once the stream ends, a still
stalled Sunshine is restarted. session.sh starts it again."""
import os, signal, socket, ssl, subprocess, time

ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE


def log(*a):
    print(time.strftime("[%F %T]"), *a, flush=True)


def answers():
    try:
        with socket.create_connection(("127.0.0.1", 47984), timeout=5) as s:
            try:
                with ctx.wrap_socket(s):
                    pass
            except ssl.SSLError:
                pass  # no client certificate: refused, but it answered
        return True
    except ConnectionRefusedError:
        return None   # not running (starting up): not a stall
    except OSError:
        return False


def udp_out():
    with open("/proc/net/snmp") as f:
        rows = [l.split() for l in f if l.startswith("Udp:")]
    return int(rows[1][rows[0].index("OutDatagrams")])


def streaming(seconds=3.0):
    a = udp_out(); time.sleep(seconds); b = udp_out()
    return (b - a) / seconds > 50


def restart():
    pids = [int(p) for p in subprocess.run(["pgrep", "-x", "sunshine"], capture_output=True, text=True).stdout.split()]
    for p in pids:
        try:
            os.kill(p, signal.SIGTERM)
        except ProcessLookupError:
            pass
    for _ in range(20):                       # up to 10 s for exactly these to end
        time.sleep(0.5)
        if not any(os.path.exists(f"/proc/{p}") for p in pids):
            return
    for p in pids:
        try:
            os.kill(p, signal.SIGKILL)
        except ProcessLookupError:
            pass


misses, told = 0, False
while True:
    a = answers()
    misses = misses + 1 if a is False else 0
    if misses >= 3:
        if streaming():
            if not told:
                log("Sunshine's HTTPS gives no answer, but a stream is running: restart once it ends")
                told = True
        else:
            log(f"Sunshine's HTTPS gave no answer for {misses * 5} s and nothing is streaming: restarting Sunshine")
            restart()
            misses, told = 0, False
    elif misses == 0 and told:
        log("Sunshine's HTTPS answers again")
        told = False
    time.sleep(5)
