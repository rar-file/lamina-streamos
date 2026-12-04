#!/usr/bin/env python3
"""watchdog.py: Sunshine's HTTPS port (47984) must answer. Every 5 s a TLS handshake on 127.0.0.1;
after 3 timeouts in a row (15 s) Sunshine is ended, and session.sh starts it again. (CI, 4 Dec
2026: its HTTPS server stopped answering for minutes while its HTTP kept answering; nobody could
connect or pair until it was restarted.)"""
import socket, ssl, subprocess, time

ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE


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


misses = 0
while True:
    a = answers()
    misses = misses + 1 if a is False else 0
    if misses >= 3:
        print(time.strftime("[%F %T]"), "Sunshine's HTTPS gave no answer for 15 s: restarting Sunshine", flush=True)
        subprocess.run(["pkill", "-x", "sunshine"])
        time.sleep(10)
        subprocess.run(["pkill", "-9", "-x", "sunshine"])
        misses = 0
    time.sleep(5)
