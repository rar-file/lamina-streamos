#!/bin/sh
# aplock_test_root.sh: CI test 17 only (v0.7.9). Passed into the test VM through QEMU fw_cfg and run
# as root by lamina-override.service at every start; never part of the image.
#
# A simulated Wi-Fi (mac80211_hwsim, two radios on one virtual "air"): wlan0 is the laptop's own
# Wi-Fi (NetworkManager), wlan1 the access point "Lamina Test" (WPA2) with a tiny DHCP server. The
# laptop knows the network from its first start on (a saved profile on its disk, autoconnect), so
# every later start joins it by itself, as a real laptop does. lamina-netd, which never runs in a VM,
# runs here (its ConditionVirtualization lifted for this start only). The test drives it over the
# "lamina.ctl" virtio port: "unlock" takes the access point lock off the profile by hand (what an
# older version did at its start), "reboot" restarts the VM cleanly.
set -x
mkdir -p /run/lamina-test /run/NetworkManager/conf.d /run/udev/rules.d /run/systemd/system/lamina-netd.service.d
printf '[keyfile]\nunmanaged-devices=interface-name:wlan1\n' > /run/NetworkManager/conf.d/99-lamina-test.conf
printf 'SUBSYSTEM=="net", KERNEL=="wlan1", ENV{NM_UNMANAGED}="1"\n' > /run/udev/rules.d/99-lamina-test.rules
udevadm control --reload 2>/dev/null || true
printf '[Unit]\nConditionVirtualization=\n' > /run/systemd/system/lamina-netd.service.d/50-lamina-test.conf
systemctl daemon-reload 2>/dev/null || true
modprobe mac80211_hwsim radios=2 || { echo "lamina-test: no mac80211_hwsim in this kernel"; exit 0; }
for i in $(seq 40); do [ -e /sys/class/net/wlan1 ] && break; sleep 0.25; done
ip -br link

P=/etc/NetworkManager/system-connections/lamina-test-wifi.nmconnection
if [ ! -f "$P" ]; then
    cat > "$P" <<'EOF'
[connection]
id=Lamina Test
uuid=6c7a1a52-5a0c-4c8e-9a51-1a2b3c4d5e6f
type=wifi
autoconnect=true
[wifi]
mode=infrastructure
ssid=Lamina Test
[wifi-security]
key-mgmt=wpa-psk
psk=lamina-wifi-7
[ipv4]
method=auto
[ipv6]
method=disabled
EOF
    chmod 0600 "$P"
    echo "lamina-test: the saved Wi-Fi profile written (first start)"
fi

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
wpa_supplicant -B -D nl80211 -i wlan1 -c /run/lamina-test/ap1.conf -P /run/lamina-test/ap1.pid || echo "lamina-test: AP failed"
ip addr add 10.77.0.1/24 dev wlan1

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
setsid python3 /run/lamina-test/dhcpd.py wlan1 10.77.0.1 > /run/lamina-test/dhcpd.log 2>&1 < /dev/null &

# the test's commands
cat > /run/lamina-test/ctl.py <<'EOF'
import os, subprocess, time
port = "/dev/virtio-ports/lamina.ctl"
while True:
    while not os.path.exists(port):
        time.sleep(0.2)
    try:
        with open(port, "rb", buffering=0) as f:
            buf = b""
            while True:
                b = f.read(128)
                if not b:
                    time.sleep(0.05)
                    continue
                buf += b
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    w = line.decode(errors="replace").split()
                    print("test-ctl:", w, flush=True)
                    if w == ["unlock"]:
                        r = subprocess.run(["nmcli", "connection", "modify", "Lamina Test", "802-11-wireless.bssid", ""],
                                           capture_output=True, text=True)
                        subprocess.run(["logger", "-t", "lamina-test", f"access point lock taken off by hand (rc {r.returncode})"])
                    elif w == ["reboot"]:
                        subprocess.run(["logger", "-t", "lamina-test", "restarting"])
                        subprocess.run(["systemctl", "reboot"])
    except OSError as e:
        print("test-ctl:", e, flush=True)
        time.sleep(0.5)
EOF
setsid -f python3 -u /run/lamina-test/ctl.py > /run/lamina-test/ctl.log 2>&1
true
