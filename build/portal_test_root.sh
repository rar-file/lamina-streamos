#!/bin/sh
# portal_test_root.sh: the hotel Wi-Fi login page test only (fw_cfg, run as root by
# lamina-override.service before NetworkManager; never part of the image).
# A simulated Wi-Fi (mac80211_hwsim, as in test 7): the open network "Lamina Cafe" with a tiny DHCP
# server and a CAPTIVE PORTAL on 10.78.0.1:80: until someone presses Connect on its login page,
# every request is sent to that page; afterwards /nm answers like the internet does
# ("NetworkManager is online"). The VM has no wired network.
set -x
mkdir -p /run/lamina-test /run/NetworkManager/conf.d /run/udev/rules.d
printf '[keyfile]\nunmanaged-devices=interface-name:wlan1\n' > /run/NetworkManager/conf.d/99-lamina-test.conf
printf 'SUBSYSTEM=="net", KERNEL=="wlan1", ENV{NM_UNMANAGED}="1"\n' > /run/udev/rules.d/99-lamina-test.rules
udevadm control --reload 2>/dev/null || true
modprobe mac80211_hwsim radios=2 || { echo "lamina-test: no mac80211_hwsim"; exit 0; }
for i in $(seq 40); do [ -e /sys/class/net/wlan1 ] && break; sleep 0.25; done
cat > /run/lamina-test/ap.conf <<'EOF'
ctrl_interface=/run/lamina-test/ap
network={
	ssid="Lamina Cafe"
	mode=2
	frequency=2437
	key_mgmt=NONE
}
EOF
wpa_supplicant -B -D nl80211 -i wlan1 -c /run/lamina-test/ap.conf -P /run/lamina-test/ap.pid || echo "lamina-test: AP failed"
ip addr add 10.78.0.1/24 dev wlan1

cat > /run/lamina-test/dhcpd.py <<'EOF'
import socket, struct, sys
iface, server = sys.argv[1], sys.argv[2]
lease = server.rsplit(".", 1)[0] + ".50"
a = socket.inet_aton
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.setsockopt(socket.SOL_SOCKET, 25, iface.encode() + b"\0")
s.bind(("0.0.0.0", 67))
while True:
    d, _ = s.recvfrom(4096)
    if len(d) < 240 or d[0] != 1 or d[236:240] != b"\x63\x82\x53\x63":
        continue
    opts, i = {}, 240
    while i < len(d) and d[i] != 255:
        if d[i] == 0:
            i += 1
            continue
        opts[d[i]] = d[i + 2:i + 2 + d[i + 1]]
        i += 2 + d[i + 1]
    kind = {1: 2, 3: 5}.get((opts.get(53) or b"\0")[0])
    if not kind:
        continue
    head = bytes([2, 1, 6, 0]) + d[4:8] + b"\0\0" + d[10:12] + b"\0" * 4 + a(lease) + a(server) + b"\0" * 4 + d[28:44]
    o = bytes([53, 1, kind, 54, 4]) + a(server) + bytes([51, 4]) + struct.pack("!I", 3600)
    o += bytes([1, 4]) + a("255.255.255.0") + bytes([3, 4]) + a(server) + bytes([6, 4]) + a(server) + b"\xff"
    s.sendto(head + b"\0" * 192 + b"\x63\x82\x53\x63" + o, ("255.255.255.255", 68))
EOF
setsid python3 /run/lamina-test/dhcpd.py wlan1 10.78.0.1 > /run/lamina-test/dhcpd.log 2>&1 < /dev/null &

cat > /run/lamina-test/portal.py <<'EOF'
import http.server, os
done = False
PAGE = """<!doctype html><html><head><meta name=viewport content="width=device-width"><title>Guest Wi-Fi</title>
<style>body{font-family:sans-serif;background:#fcfcfa;color:#28282c;text-align:center;padding-top:60px}
input{font-size:16px;padding:8px;width:300px;margin:6px} button{font-size:17px;padding:10px 0;width:320px;
background:#2468be;color:#fff;border:0;border-radius:8px;margin-top:14px}</style></head><body>
<h1>Welcome</h1><p>Free Wi-Fi for cafe guests</p><form method=post action=/login>
<input name=name placeholder="Your name"><br><label><input type=checkbox name=terms checked style="width:auto"> I accept the terms of use</label><br>
<button type=submit autofocus>Connect</button></form></body></html>"""

def mark(t):
    try:
        up = open("/proc/uptime").read().split()[0]
        with open("/dev/virtio-ports/lamina.markers", "w") as m:
            m.write(f"LAMINA {up} portal-sim: {t}\n")
    except OSError:
        pass

class H(http.server.BaseHTTPRequestHandler):
    def send(self, code, body=b"", loc=None):
        self.send_response(code)
        if loc:
            self.send_header("Location", loc)
        self.send_header("Content-Type", "text/html; charset=utf-8" if body.startswith(b"<") else "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/nm") and done:
            return self.send(200, b"NetworkManager is online")
        if self.path.startswith("/login"):
            mark(f"login page served to {self.headers.get('User-Agent', '?')[:60]}")
            return self.send(200, PAGE.encode())
        self.send(302, b"", "http://10.78.0.1/login")

    def do_POST(self):
        global done
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        done = True
        mark("Connect pressed: online")
        self.send(200, b"<!doctype html><h1 style='font-family:sans-serif;text-align:center'>You're online. Enjoy!</h1>")

    def log_message(self, *a):
        pass

http.server.ThreadingHTTPServer(("10.78.0.1", 80), H).serve_forever()
EOF
setsid python3 /run/lamina-test/portal.py > /run/lamina-test/portal.log 2>&1 < /dev/null &
sleep 1
echo "lamina-test: simulated cafe Wi-Fi with a login page ready"
