#!/bin/sh
# input_race_root.sh: test 13's setup inside the VM (root, early boot, via fw_cfg test-root.sh).
# A real laptop's built-in keyboard is there before lamina-stream starts, but its /dev/input/eventN
# is still root:root 0600 until udev gives it to group input; on a fast machine lamina-stream
# looked at it in that moment, failed to open it, and never tried again (ThinkPad X13, 5 Dec).
# Here: a uinput keyboard ("Lamina race keyboard") made before lamina-stream starts, its node kept
# root:root 0600 by our own udev rule; 8 s after lamina-stream has started, the node gets group
# input and mode 0660 by hand (no udev event at all, the hardest case); then the keyboard types
# Ctrl+Alt+Shift+W (the Wi-Fi screen) and, 3 s later, Esc. The test expects both on screen.
modprobe uinput 2>/dev/null
mkdir -p /run/udev/rules.d
printf '%s\n' 'SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Lamina race keyboard", GROUP="root", MODE="0600"' \
    > /run/udev/rules.d/99-lamina-race.rules
udevadm control --reload 2>/dev/null
python3 - > /run/lamina/race.log 2>&1 <<'PY' &
import fcntl, glob, os, struct, subprocess, time

EV_SYN, EV_KEY = 0, 1
KEY_ESC, KEY_W, KEY_LEFTCTRL, KEY_LEFTSHIFT, KEY_LEFTALT = 1, 17, 29, 42, 56
UI_SET_EVBIT, UI_SET_KEYBIT, UI_DEV_CREATE = 0x40045564, 0x40045565, 0x5501
def mark(msg):
    line = f"LAMINA {open('/proc/uptime').read().split()[0]} {msg}\n"
    try:
        with open("/dev/virtio-ports/lamina.markers", "a") as m:
            m.write(line)
    except OSError:
        print(line, end="")


fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
fcntl.ioctl(fd, UI_SET_EVBIT, EV_KEY)
for k in range(1, 120):                      # a whole keyboard (KEY_Q makes it one for lamina-stream)
    fcntl.ioctl(fd, UI_SET_KEYBIT, k)
name = b"Lamina race keyboard"
dev = name + b"\0" * (80 - len(name)) + struct.pack("<HHHHI", 0x06, 0x1234, 0x5678, 1, 0) + b"\0" * (4 * 64 * 4)
os.write(fd, dev)
fcntl.ioctl(fd, UI_DEV_CREATE)


def node():
    for n in glob.glob("/sys/class/input/event*/device/name"):
        if open(n).read().strip() == name.decode():
            return "/dev/input/" + n.split("/")[4]
    return None


t = time.monotonic()
while node() is None and time.monotonic() - t < 5:
    time.sleep(0.05)
nd = node()
subprocess.run(["udevadm", "settle", "-t", "5"])
os.chown(nd, 0, 0)                           # as devtmpfs makes it, whatever udev did meanwhile
os.chmod(nd, 0o600)
st = os.stat(nd)
mark(f"race: {nd} made, mode {st.st_mode & 0o777:o} uid {st.st_uid} gid {st.st_gid}")
open("/run/lamina/race-ready", "w").close()
while subprocess.run(["pgrep", "-x", "lamina-stream"], capture_output=True).returncode != 0:
    time.sleep(0.1)
mark(f"race: lamina-stream is running; the node stays 0600 for 8 s")
time.sleep(8)
gid = int(subprocess.run(["getent", "group", "input"], capture_output=True, text=True).stdout.split(":")[2])
os.chown(nd, 0, gid)
os.chmod(nd, 0o660)
mark(f"race: {nd} now group input, 0660 (no udev event)")


def key(code, value):
    for typ, c, v in ((EV_KEY, code, value), (EV_SYN, 0, 0)):
        os.write(fd, struct.pack("qqHHi", 0, 0, typ, c, v))


time.sleep(3)
for k in (KEY_LEFTCTRL, KEY_LEFTALT, KEY_LEFTSHIFT, KEY_W):
    key(k, 1); time.sleep(0.03)
for k in (KEY_W, KEY_LEFTSHIFT, KEY_LEFTALT, KEY_LEFTCTRL):
    key(k, 0); time.sleep(0.03)
mark("race: typed Ctrl+Alt+Shift+W")
time.sleep(3)
key(KEY_ESC, 1); time.sleep(0.05); key(KEY_ESC, 0)
mark("race: typed Esc")
time.sleep(120)
PY
# the keyboard is there (and unreadable) before lamina-stream starts
i=0
while [ ! -e /run/lamina/race-ready ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
exit 0
