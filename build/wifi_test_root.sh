#!/bin/sh
# wifi_test_root.sh: CI test 7 only. Passed into the test VM through QEMU fw_cfg and run as root
# by lamina-override.service before NetworkManager starts; never part of the image.
#
# A simulated Wi-Fi: mac80211_hwsim makes three radios on one virtual "air". wlan0 is the
# laptop's own Wi-Fi (NetworkManager, our Wi-Fi screen); wlan1 is the access point
# "Lamina Test" (WPA2, password lamina-wifi-7, with a tiny DHCP server); wlan2 is the open
# access point "Lamina Cafe". The VM has no wired network, so the Wi-Fi screen must come up by
# itself, list both, refuse a wrong password and join with the right one.
set -x
mkdir -p /run/lamina-test /run/NetworkManager/conf.d /run/udev/rules.d
# the access points are not NetworkManager's
printf '[keyfile]\nunmanaged-devices=interface-name:wlan1;interface-name:wlan2\n' > /run/NetworkManager/conf.d/99-lamina-test.conf
printf 'SUBSYSTEM=="net", KERNEL=="wlan1|wlan2", ENV{NM_UNMANAGED}="1"\n' > /run/udev/rules.d/99-lamina-test.rules
udevadm control --reload 2>/dev/null || true
modprobe mac80211_hwsim radios=3 || { echo "lamina-test: no mac80211_hwsim in this kernel"; exit 0; }
for i in $(seq 40); do [ -e /sys/class/net/wlan2 ] && break; sleep 0.25; done
ip -br link

cat > /run/lamina-test/ap1.conf <<'EOF'
ctrl_interface=/run/lamina-test/ap1
network={
	ssid="Lamina Test"
	mode=2
	frequency=2412
	key_mgmt=WPA-PSK
	proto=RSN
	pairwise=CCMP
	group=CCMP
	psk="lamina-wifi-7"
}
EOF
cat > /run/lamina-test/ap2.conf <<'EOF'
ctrl_interface=/run/lamina-test/ap2
network={
	ssid="Lamina Cafe"
	mode=2
	frequency=2437
	key_mgmt=NONE
}
EOF
wpa_supplicant -B -D nl80211 -i wlan1 -c /run/lamina-test/ap1.conf -P /run/lamina-test/ap1.pid || echo "lamina-test: AP 1 failed"
wpa_supplicant -B -D nl80211 -i wlan2 -c /run/lamina-test/ap2.conf -P /run/lamina-test/ap2.pid || echo "lamina-test: AP 2 failed"
ip addr add 10.77.0.1/24 dev wlan1
ip addr add 10.78.0.1/24 dev wlan2

# a minimal DHCP server (one lease per access point) so NetworkManager gets an address
cat > /run/lamina-test/dhcpd.py <<'EOF'
import socket, struct, sys
iface, server = sys.argv[1], sys.argv[2]
lease = server.rsplit(".", 1)[0] + ".50"
a = socket.inet_aton
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
s.setsockopt(socket.SOL_SOCKET, 25, iface.encode() + b"\0")        # SO_BINDTODEVICE
s.bind(("0.0.0.0", 67))
print("dhcpd on", iface, flush=True)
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
    kind = {1: 2, 3: 5}.get((opts.get(53) or b"\0")[0])           # DISCOVER -> OFFER, REQUEST -> ACK
    if not kind:
        continue
    head = bytes([2, 1, 6, 0]) + d[4:8] + b"\0\0" + d[10:12] + b"\0" * 4 + a(lease) + a(server) + b"\0" * 4 + d[28:44]
    o = bytes([53, 1, kind, 54, 4]) + a(server) + bytes([51, 4]) + struct.pack("!I", 3600)
    o += bytes([1, 4]) + a("255.255.255.0") + bytes([3, 4]) + a(server) + bytes([6, 4]) + a(server) + b"\xff"
    s.sendto(head + b"\0" * 192 + b"\x63\x82\x53\x63" + o, ("255.255.255.255", 68))
    print("dhcp", "offer" if kind == 2 else "ack", lease, flush=True)
EOF
setsid python3 /run/lamina-test/dhcpd.py wlan1 10.77.0.1 > /run/lamina-test/dhcpd1.log 2>&1 < /dev/null &
setsid python3 /run/lamina-test/dhcpd.py wlan2 10.78.0.1 > /run/lamina-test/dhcpd2.log 2>&1 < /dev/null &
sleep 1
iw dev 2>/dev/null | grep -E "Interface|ssid|type" || true
echo "lamina-test: simulated Wi-Fi ready"
