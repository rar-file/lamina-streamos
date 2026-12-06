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
import fcntl, glob, os, struct, sys, time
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

# v0.7.9: a touchscreen (multitouch, INPUT_PROP_DIRECT, like the ThinkPad X13's), only when the test
# asks for it (LAMINA_TEST_TOUCH=1): "tap X Y" (0..1 of the screen) touches and lifts one finger
tfd = None
TW, TH = 1919, 1079
if os.environ.get("LAMINA_TEST_TOUCH") == "1":
    UI_SET_KEYBIT, UI_SET_ABSBIT, UI_SET_PROPBIT, UI_ABS_SETUP = 0x40045565, 0x40045567, 0x4004556E, 0x401C5504
    EV_KEY, EV_ABS, BTN_TOUCH = 1, 3, 0x14A
    ABS_X, ABS_Y, MT_SLOT, MT_X, MT_Y, MT_ID = 0x00, 0x01, 0x2F, 0x35, 0x36, 0x39
    tfd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
    fcntl.ioctl(tfd, UI_SET_EVBIT, EV_KEY)
    fcntl.ioctl(tfd, UI_SET_KEYBIT, BTN_TOUCH)
    fcntl.ioctl(tfd, UI_SET_EVBIT, EV_ABS)
    fcntl.ioctl(tfd, UI_SET_PROPBIT, 1)                       # INPUT_PROP_DIRECT
    for code, mx in ((ABS_X, TW), (ABS_Y, TH), (MT_SLOT, 9), (MT_X, TW), (MT_Y, TH), (MT_ID, 65535)):
        fcntl.ioctl(tfd, UI_SET_ABSBIT, code)
        fcntl.ioctl(tfd, UI_ABS_SETUP, struct.pack("HHiiiiii", code, 0, 0, 0, mx, 0, 0, 10))
    fcntl.ioctl(tfd, UI_DEV_SETUP, struct.pack("HHHH80sI", 0x18, 0x2386, 0x4B26, 1, b"Lamina test touchscreen", 0))
    fcntl.ioctl(tfd, UI_DEV_CREATE)
    print("test-ctl: touchscreen made", flush=True)
tid = 0

def ev(f, t, c, v):
    os.write(f, struct.pack("qqHHi", 0, 0, t, c, v))

def tap(x, y, hold=0.08):
    global tid
    tid += 1
    px, py = int(x * TW), int(y * TH)
    for t, c, v in ((EV_ABS, MT_SLOT, 0), (EV_ABS, MT_ID, tid), (EV_ABS, MT_X, px), (EV_ABS, MT_Y, py),
                    (EV_KEY, BTN_TOUCH, 1), (EV_ABS, ABS_X, px), (EV_ABS, ABS_Y, py), (EV_SYN, 0, 0)):
        ev(tfd, t, c, v)
    time.sleep(hold)
    for t, c, v in ((EV_ABS, MT_SLOT, 0), (EV_ABS, MT_ID, -1), (EV_KEY, BTN_TOUCH, 0), (EV_SYN, 0, 0)):
        ev(tfd, t, c, v)

# v0.7.9: the line on the first ("Wi-Fi") card: "pause MS" holds what this Lamina sends for MS ms
# (a Wi-Fi scan: the round trip jumps, nothing is lost); "loss PCT SECONDS" loses PCT % of what
# comes in for SECONDS (a burst)
import subprocess, threading
def wifi_if():
    for a in glob.glob("/sys/class/net/*/address"):
        if open(a).read().strip() == "52:54:00:57:00:01":
            return a.split("/")[4]
    return ""
ifb_ready = False
def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    print("test-ctl: $", cmd, r.returncode, r.stderr.strip()[:120], flush=True)
def ifb():
    global ifb_ready
    i = wifi_if()
    if not ifb_ready:
        sh("modprobe ifb numifbs=1; modprobe sch_netem; ip link set ifb0 up")
        sh(f"tc qdisc add dev {i} handle ffff: ingress")
        sh(f"tc filter add dev {i} parent ffff: protocol all u32 match u32 0 0 action mirred egress redirect dev ifb0")
        ifb_ready = True
    return i
def pause(ms):
    # both ways, as when the radio leaves its channel to scan: what is sent and what arrives waits
    i = ifb()
    sh(f"tc qdisc replace dev {i} root netem delay {int(ms)}ms limit 10000")
    sh(f"tc qdisc replace dev ifb0 root netem delay {int(ms)}ms limit 10000")
    time.sleep(0.25)
    # back to no delay with the same qdisc (deleting it would drop what waits in it: a scan loses nothing)
    sh(f"tc qdisc change dev {i} root netem delay 0ms limit 10000")
    sh("tc qdisc change dev ifb0 root netem delay 0ms limit 10000")
def loss(pct, secs):
    ifb()
    sh(f"tc qdisc replace dev ifb0 root netem loss {float(pct)}% limit 10000")
    time.sleep(float(secs))
    sh("tc qdisc change dev ifb0 root netem loss 0% limit 10000")

# v0.7.13: a power key ("powerkey SECONDS": held that long), made at its first use
pkfd = None
def powerkey(secs):
    global pkfd
    if pkfd is None:
        pkfd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
        fcntl.ioctl(pkfd, UI_SET_EVBIT, 1)
        fcntl.ioctl(pkfd, 0x40045565, 116)            # UI_SET_KEYBIT, KEY_POWER
        fcntl.ioctl(pkfd, UI_DEV_SETUP, struct.pack("HHHH80sI", 0x19, 0x4C41, 0x0003, 1, b"Lamina test power key", 0))
        fcntl.ioctl(pkfd, UI_DEV_CREATE)
        time.sleep(4)                                  # lamina-power looks for new devices every 3 s
    os.write(pkfd, struct.pack("qqHHi", 0, 0, 1, 116, 1) + struct.pack("qqHHi", 0, 0, 0, 0, 0))
    time.sleep(secs)
    os.write(pkfd, struct.pack("qqHHi", 0, 0, 1, 116, 0) + struct.pack("qqHHi", 0, 0, 0, 0, 0))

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
                    elif w[:1] == ["powerkey"] and len(w) == 2:
                        threading.Thread(target=powerkey, args=(float(w[1]),), daemon=True).start()
                    elif w[:1] == ["tap"] and len(w) == 3 and tfd is not None:
                        tap(float(w[1]), float(w[2]))
                    elif w[:1] == ["pause"] and len(w) == 2:
                        threading.Thread(target=pause, args=(int(w[1]),), daemon=True).start()
                    elif w[:1] == ["loss"] and len(w) == 3:
                        threading.Thread(target=loss, args=(w[1], w[2]), daemon=True).start()
                    print("test-ctl:", w, flush=True)
    except OSError as e:
        print("test-ctl:", e, flush=True)
        time.sleep(0.5)
EOF
LAMINA_TEST_TOUCH="${LAMINA_TEST_TOUCH:-}" setsid -f python3 -u /run/lamina-test/ctl.py > /run/lamina-test/ctl.log 2>&1
true
