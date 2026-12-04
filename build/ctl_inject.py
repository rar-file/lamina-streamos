#!/usr/bin/env python3
"""ctl_inject.py PCAP [PORT] [COUNT]: send stale control packets into the running stream (CI only).

What reached Sunshine after a Wi-Fi/4G switch (ctl_tagcheck.py, CI run 11): control packets of the
PREVIOUS connection, encrypted with that connection's key, attributed by ENet to the current one
(same peer slot 0, session 0; ENet's sender-address check is off). Stock Sunshine ends the session
on the first ("Failed to verify tag"); Lamina Host (patch 0002) drops it and logs it.

This takes the last COUNT (default 1) encrypted control messages of an earlier connection from the
capture and sends each to Sunshine's control port (127.0.0.1:47999) as one ENet "unsequenced" command
for peer 0, session 0, so ENet hands them to Sunshine at once: a burst, as after a 4G -> Wi-Fi switch
(CI run 16: 7 at once). Prints what it sent (sizes only)."""
import os, socket, struct, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ctl_tagcheck as t  # noqa: E402  (pcap and ENet parsing)

pcap, port = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else t.CTL_PORT
count = int(sys.argv[3]) if len(sys.argv) > 3 else 1
flows = {}
for ts, sport, dport, payload in t.packets(pcap):
    if dport != port:
        continue
    for peer, session, kind, msg in t.enet_messages(payload):
        if msg and len(msg) >= 24 and struct.unpack("<H", msg[:2])[0] == 1:
            f = flows.setdefault(sport, {"first": ts, "last": ts, "msgs": [], "peer": peer, "session": session})
            f["last"], f["peer"], f["session"] = ts, peer, session
            f["msgs"].append(msg)
order = sorted(flows.items(), key=lambda kv: kv[1]["first"])
if len(order) < 2:
    sys.exit("ctl_inject: no earlier connection in the capture")
current = order[-1][1]
old = order[-2][1]
msgs = old["msgs"][-count:]
hdr = struct.pack(">H", (current["session"] << 12) | current["peer"])
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for i, msg in enumerate(msgs):
    cmd = bytes([9 | 0x40, 0]) + struct.pack(">HHH", 0, 30000 + i, len(msg))   # SEND_UNSEQUENCED
    s.sendto(hdr + cmd + msg, ("127.0.0.1", port))
print(f"ctl_inject: sent {len(msgs)} stale control message(s) ({', '.join(str(len(m)) for m in msgs)} B, from the "
      f"connection before the current one) to peer {current['peer']} session {current['session']}")
