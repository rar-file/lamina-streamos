#!/bin/sh
# lid_test_root.sh: feature tests only. Passed into the test VM through QEMU fw_cfg and run as root
# by lamina-override.service; never part of the image.
#
# A laptop lid for a VM: a uinput device that reports a lid switch (SW_LID), exactly what a real
# laptop's lid looks like to Linux, driven by the test harness over the "lamina.ctl" virtio port:
# "close" / "open". lamina-power watches it like any lid.
set -x
modprobe uinput
mkdir -p /run/lamina-test
cat > /run/lamina-test/lid.py <<'EOF'
import fcntl, os, struct, sys, time
UI_SET_EVBIT, UI_SET_SWBIT, UI_DEV_SETUP, UI_DEV_CREATE = 0x40045564, 0x4004556D, 0x405C5503, 0x5501
EV_SYN, EV_SW, SW_LID = 0, 5, 0
fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
fcntl.ioctl(fd, UI_SET_EVBIT, EV_SW)
fcntl.ioctl(fd, UI_SET_SWBIT, SW_LID)
fcntl.ioctl(fd, UI_DEV_SETUP, struct.pack("HHHH80sI", 0x19, 0x4C41, 0x0001, 1, b"Lamina test lid", 0))
fcntl.ioctl(fd, UI_DEV_CREATE)
print("lid-sim: lid device made", flush=True)

def emit(v):
    os.write(fd, struct.pack("qqHHi", 0, 0, EV_SW, SW_LID, v) + struct.pack("qqHHi", 0, 0, EV_SYN, 0, 0))
    print("lid-sim:", "closed" if v else "opened", flush=True)

port = "/dev/virtio-ports/lamina.ctl"
while True:
    while not os.path.exists(port):
        time.sleep(0.2)
    try:
        with open(port, "rb", buffering=0) as f:
            buf = b""
            while True:
                b = f.read(64)
                if not b:
                    time.sleep(0.05)
                    continue
                buf += b
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    if line.strip() == b"close":
                        emit(1)
                    elif line.strip() == b"open":
                        emit(0)
    except OSError as e:
        print("lid-sim:", e, flush=True)
        time.sleep(0.5)
EOF
setsid -f python3 -u /run/lamina-test/lid.py > /run/lamina-test/lid.log 2>&1
true
