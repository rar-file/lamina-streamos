#!/usr/bin/env python3
"""stats_receiver.py: the Lamina's 5-second stream reports (frame rate, encode time on this PC,
network, decode), which lamina-hostlink passes on from Lamina Link (tcp 47901), kept in
/var/log/lamina/lamina-stats.log (numbers only; the file is cut back past 5 MB)."""
import os, socketserver, time

LOG = "/var/log/lamina/lamina-stats.log"


class H(socketserver.StreamRequestHandler):
    def handle(self):
        for raw in self.rfile:
            line = raw.decode("utf-8", "replace").strip()
            if not line:
                continue
            try:
                if os.path.getsize(LOG) > 5 << 20:
                    os.replace(LOG, LOG + ".1")
            except OSError:
                pass
            with open(LOG, "a") as f:
                f.write(time.strftime("[%F %T] ") + line[:2000] + "\n")


class S(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True


S(("127.0.0.1", 47901), H).serve_forever()
