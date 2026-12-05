#!/bin/sh
# feat_test_root.sh: feature tests only. Passed into the test VM through QEMU fw_cfg and run as root
# by lamina-override.service (after it copied the test's settings to /run/lamina/override.conf,
# before NetworkManager starts); never part of the image. What it sets up:
#   - a lid (uinput SW_LID, exactly what a laptop lid looks like to Linux) and a pretend battery and
#     backlight (LAMINA_BATTERY_SIM / LAMINA_BACKLIGHT_SIM point lamina-power at them), all driven
#     by the test over the "lamina.ctl" virtio port: "close", "open", "battery 15 Discharging"
#   - "4G": the second network card (MAC 52:54:00:44:00:01) is a metered network with mobile
#     broadband's route metric (700), so the first card ("Wi-Fi", 52:54:00:57:00:01) is preferred
#   - a slow, bloated line on the first card when LAMINA_TEST_SHAPE_DOWN is set (like the owner's
#     line: a deep queue in front of a few Mbit/s)
. /run/lamina/override.conf 2>/dev/null       # (never traced: it holds the test's Lamina Link key)
set -x
mkdir -p /run/lamina-test/backlight /run/NetworkManager/system-connections
echo "${LAMINA_TEST_BATTERY:-80 Charging}" > /run/lamina-test/battery
echo 100 > /run/lamina-test/backlight/max_brightness
echo 100 > /run/lamina-test/backlight/brightness

# (written whether or not that card is there yet: it matches by MAC, and on v0.7's quicker boot this
# runs before the network cards are probed; a profile for a card that never comes does nothing)
if [ -n "${LAMINA_TEST_4G:-1}" ]; then
    cat > /run/NetworkManager/system-connections/lamina-4g.nmconnection <<'EOF'
[connection]
id=lamina-test-4g
type=ethernet
metered=1
autoconnect-priority=10
[ethernet]
mac-address=52:54:00:44:00:01
[ipv4]
method=auto
route-metric=700
[ipv6]
method=disabled
EOF
    chmod 0600 /run/NetworkManager/system-connections/lamina-4g.nmconnection
fi

if [ -n "${LAMINA_TEST_SHAPE_DOWN:-}" ]; then
  (   # in the background, once the "Wi-Fi" card is there (v0.7 runs this before the cards are probed)
    for _ in $(seq 100); do grep -qil 52:54:00:57:00:01 /sys/class/net/*/address 2>/dev/null && break; sleep 0.1; done
    IF=$(basename "$(dirname "$(grep -il 52:54:00:57:00:01 /sys/class/net/*/address | head -1)")")
    modprobe ifb numifbs=1; modprobe sch_netem
    ip link set ifb0 up
    tc qdisc add dev "$IF" handle ffff: ingress
    tc filter add dev "$IF" parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb0
    tc qdisc add dev ifb0 root netem delay 4ms rate "$LAMINA_TEST_SHAPE_DOWN" limit "${LAMINA_TEST_SHAPE_QUEUE:-300}"
    [ -n "${LAMINA_TEST_SHAPE_UP:-}" ] && tc qdisc add dev "$IF" root netem rate "$LAMINA_TEST_SHAPE_UP" limit "${LAMINA_TEST_SHAPE_QUEUE:-300}"
    tc -s qdisc show
  ) > /run/lamina-test/shape.log 2>&1 &
fi

modprobe uinput
cat > /run/lamina-test/ctl.py <<'EOF'
import fcntl, os, struct, sys, time
UI_SET_EVBIT, UI_SET_SWBIT, UI_DEV_SETUP, UI_DEV_CREATE = 0x40045564, 0x4004556D, 0x405C5503, 0x5501
EV_SYN, EV_SW, SW_LID = 0, 5, 0
fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
fcntl.ioctl(fd, UI_SET_EVBIT, EV_SW)
fcntl.ioctl(fd, UI_SET_SWBIT, SW_LID)
fcntl.ioctl(fd, UI_DEV_SETUP, struct.pack("HHHH80sI", 0x19, 0x4C41, 0x0001, 1, b"Lamina test lid", 0))
fcntl.ioctl(fd, UI_DEV_CREATE)
print("test-ctl: lid device made", flush=True)

def lid(v):
    os.write(fd, struct.pack("qqHHi", 0, 0, EV_SW, SW_LID, v) + struct.pack("qqHHi", 0, 0, EV_SYN, 0, 0))
    try:                       # a lid stays as it was over a restart (the disk keeps it until QEMU ends)
        os.makedirs("/var/lib/lamina-test", exist_ok=True)
        open("/var/lib/lamina-test/lid", "w").write(f"{v}\n")
    except OSError:
        pass

try:
    if open("/var/lib/lamina-test/lid").read().strip() == "1":
        time.sleep(0.2)
        lid(1)
        print("test-ctl: the lid is still closed from before the restart", flush=True)
except OSError:
    pass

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
                    if w == ["close"]:
                        lid(1)
                    elif w == ["open"]:
                        lid(0)
                    elif w[:1] == ["battery"] and len(w) == 3:
                        open("/run/lamina-test/battery", "w").write(f"{int(w[1])} {w[2]}\n")
                    print("test-ctl:", w, flush=True)
    except OSError as e:
        print("test-ctl:", e, flush=True)
        time.sleep(0.5)
EOF
setsid -f python3 -u /run/lamina-test/ctl.py > /run/lamina-test/ctl.log 2>&1
true
