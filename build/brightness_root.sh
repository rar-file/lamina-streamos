#!/bin/sh
# brightness_root.sh: test 14's setup inside the VM (root, early boot, via fw_cfg test-root.sh).
#   - a simulated backlight (LAMINA_BACKLIGHT_SIM=/run/lamina/bl-sim): max 100, left by the
#     "firmware" at 5 (22 % on the perceptual curve), made again at every boot;
#   - a uinput device with only the brightness keys (like a laptop's "Video Bus": not a keyboard,
#     so lamina-stream reads it but does not grab it);
#   - two sound cards: a "HDMI" card first (snd-dummy, id HDMI, card 0, as on a real laptop whose
#     graphics chip comes first) and the VM's own HDA codec after it;
#   - on the first boot only (no level remembered yet): brightness up once, down 12 times (to the
#     floor and past it), up twice: 70 -> 80 -> ... -> 10 -> 20 -> 30 %. The second boot must come
#     back at 30 %, remembered.
# v0.7.10: on the first boot the backlight comes 8 s late (as amdgpu_bl0 came after lamina-power
# on the ThinkPad X13 once v0.7.9 started sooner); lamina-power must find it then
mk_bl() {
    mkdir -p /run/lamina/bl-sim.new && echo 100 > /run/lamina/bl-sim.new/max_brightness &&
        echo 5 > /run/lamina/bl-sim.new/brightness && mv /run/lamina/bl-sim.new /run/lamina/bl-sim
}
if [ -s /var/lib/lamina/backlight ]; then mk_bl; else (sleep 8; mk_bl) & fi
# the HDMI card first
if modprobe -r snd_hda_intel 2>/dev/null; then
    modprobe snd-dummy index=0 id=HDMI pcm_devs=1 2>/dev/null || echo "test: no snd-dummy"
    modprobe snd_hda_intel 2>/dev/null
fi
modprobe uinput 2>/dev/null
[ -w /dev/virtio-ports/lamina.markers ] && printf 'LAMINA %s bl-test: sound cards in order: %s\n' \
    "$(cut -d' ' -f1 /proc/uptime)" "$(cat /proc/asound/card*/id 2>/dev/null | xargs)" > /dev/virtio-ports/lamina.markers
first=1
[ -s /var/lib/lamina/backlight ] && first=0
FIRST=$first python3 - > /run/lamina/bl-keys.log 2>&1 <<'PY' &
import fcntl, os, struct, subprocess, time


def mark(msg):
    line = f"LAMINA {open('/proc/uptime').read().split()[0]} {msg}\n"
    try:
        with open("/dev/virtio-ports/lamina.markers", "a") as m:
            m.write(line)
    except OSError:
        print(line, end="", flush=True)


EV_SYN, EV_KEY, KEY_BRIGHTNESSDOWN, KEY_BRIGHTNESSUP = 0, 1, 224, 225
fd = os.open("/dev/uinput", os.O_WRONLY | os.O_NONBLOCK)
fcntl.ioctl(fd, 0x40045564, EV_KEY)                     # UI_SET_EVBIT
for k in (KEY_BRIGHTNESSDOWN, KEY_BRIGHTNESSUP):
    fcntl.ioctl(fd, 0x40045565, k)                      # UI_SET_KEYBIT
name = b"Lamina brightness keys"
os.write(fd, name + b"\0" * (80 - len(name)) + struct.pack("<HHHHI", 0x19, 0, 6, 0, 0) + b"\0" * 1024)
fcntl.ioctl(fd, 0x5501)                                 # UI_DEV_CREATE
if os.environ.get("FIRST") != "1":
    mark("bl-test: second boot, no keys")
    time.sleep(300)
    raise SystemExit
t = time.monotonic()
while not os.path.exists("/run/lamina/backlight") or subprocess.run(["pgrep", "-x", "lamina-stream"], capture_output=True).returncode:
    if time.monotonic() - t > 60:
        mark("bl-test: lamina-power or lamina-stream never came"); raise SystemExit
    time.sleep(0.2)
time.sleep(4)                                           # lamina-stream has its input devices by now


def press(k, n=1):
    for _ in range(n):
        for v in (1, 0):
            os.write(fd, struct.pack("qqHHi", 0, 0, EV_KEY, k, v))
            os.write(fd, struct.pack("qqHHi", 0, 0, EV_SYN, 0, 0))
            time.sleep(0.05)
        time.sleep(0.25)


press(KEY_BRIGHTNESSUP)
mark("bl-test: pressed brightness up")
time.sleep(1)
press(KEY_BRIGHTNESSDOWN, 12)
mark("bl-test: pressed brightness down 12 times")
time.sleep(1)
press(KEY_BRIGHTNESSUP, 2)
mark("bl-test: pressed brightness up twice; raw now " + open("/run/lamina/bl-sim/brightness").read().strip())
time.sleep(300)
PY
exit 0
