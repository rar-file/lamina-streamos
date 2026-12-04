#!/usr/bin/env python3
"""ctl_inject.py PCAP [PORT]: send ONE stale control packet into the running stream (CI only).

What reached Sunshine after a Wi-Fi/4G switch (ctl_tagcheck.py, CI run 11): control packets of the
PREVIOUS connection, encrypted with that connection's key, attributed by ENet to the current one
(same peer slot 0, session 0; ENet's sender-address check is off). Stock Sunshine ends the session
on the first ("Failed to verify tag"); Lamina Host (patch 0002) drops it and logs it.

This takes the last encrypted control message of an earlier connection from the capture and sends it
to Sunshine's control port (127.0.0.1:47999) as one ENet "unsequenced" command for peer 0, session 0,
so ENet hands it to Sunshine at once. Prints what it sent (sizes only)."""
import os, socket, struct, sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import ctl_tagcheck as t  # noqa: E402  (pcap and ENet parsing)

pcap, port = sys.argv[1], int(sys.argv[2]) if len(sys.argv) > 2 else t.CTL_PORT
flows = {}
for ts, sport, dport, payload in t.packets(pcap):
    if dport != port:
        continue
    for peer, session, kind, msg in t.enet_messages(payload):
        if msg and len(msg) >= 24 and struct.unpack("<H", msg[:2])[0] == 1:
            f = flows.setdefault(sport, {"first": ts, "last": ts, "msg": None, "peer": peer, "session": session})
            f["last"], f["msg"], f["peer"], f["session"] = ts, msg, peer, session
order = sorted(flows.items(), key=lambda kv: kv[1]["first"])
if len(order) < 2:
    sys.exit("ctl_inject: no earlier connection in the capture")
current = order[-1][1]
old = order[-2][1]
msg = old["msg"]
hdr = struct.pack(">H", (current["session"] << 12) | current["peer"])
cmd = bytes([9 | 0x40, 0]) + struct.pack(">HHH", 0, 30000, len(msg))   # SEND_UNSEQUENCED, group 30000
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.sendto(hdr + cmd + msg, ("127.0.0.1", port))
print(f"ctl_inject: sent 1 stale control message ({len(msg)} B, from the connection before the current one) "
      f"to peer {current['peer']} session {current['session']}")
