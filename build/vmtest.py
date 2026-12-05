#!/usr/bin/env python3
"""vmtest.py: boot the built disk in QEMU (KVM if available), watch the guest's timing marks and
take screenshots over QMP. Disks are opened with -snapshot, so the image is never changed.

usage: vmtest.py DISK OUTDIR [--seconds 150] [--override FILE] [--res 1920x1080] [--tag NAME]
                 [--uefi] [--secureboot] [--usb] [--expect TEXT ...] [--meter-test]
                 [--no-net] [--root-script FILE] [--wifi-test] [--pair-test DIR] [--update-test]

  --override FILE   pass FILE as fw_cfg opt/lamina/stream.conf (the guest's test hook)
  --uefi            q35 + OVMF (UEFI) instead of pc + SeaBIOS
  --secureboot      UEFI with Secure Boot enforced (Microsoft keys enrolled)
  --usb             the disk is a USB stick (usb-storage on xHCI) instead of virtio
  --expect TEXT     fail unless a guest marker containing TEXT appears (repeatable)
  --meter-test      after the PIN screen: Ctrl+Alt+Shift+L -> the lag meter must appear;
                    again -> it must be gone; then Ctrl+Alt+Shift+S -> the pacing label must
                    show top centre, and be gone two seconds later
  --no-net          no network card at all (a laptop with only Wi-Fi)
  --net-late S      the network cable is in only S seconds after the start (a laptop whose Wi-Fi
                    comes up later)
  --root-script F   pass F as fw_cfg opt/lamina/test-root.sh (run as root early in the guest)
  --wifi-test       the Wi-Fi screen with build/wifi_test_root.sh's simulated Wi-Fi: it must show
                    by itself, list "Lamina Test", refuse a wrong password, join with the right
                    one, come back on Ctrl+Alt+Shift+W and close on Esc
  --pair-test DIR   copy the pattern: read the 3x3 pattern off the Lamina's screen (like a person),
                    write it to DIR/pattern.txt for fakehost.py --pair (the fake Lamina Host); then
                    Ctrl+Alt+Shift+P must bring the classic PIN screen
  --pin-fallback    when the pattern screen comes up, press Ctrl+Alt+Shift+P (the PIN screen; a test
                    run's LAMINA_PIN is then accepted on the PC's side)
  --stream-samples N  a REAL PC's picture: never saved. No screenshots at all once the stream is
                    up; every 5 s for N seconds a screendump is reduced to numbers (mean light
                    level, spread, share of near-black pixels) and deleted at once; then the run
                    ends. Writes OUTDIR/<tag>-samples.txt
  --update-test     the guest updates itself and restarts (several boots in one run): no periodic
                    screenshots (a deliberately broken version shows no screen of ours); one is
                    taken when "Updated to v..." is drawn

Every screenshot must be OUR screen (graphite with text on it), and the lag meter's corner must
be empty unless the meter was switched on (it is off by default). Screens taken while the
self-test plays its video are exempt from the graphite rule (that picture is ours too) and kept.
Writes OUTDIR/<tag>-*.png, -markers.log, -journal.log, -serial.log, -timeline.txt, -summary.txt
"""
import argparse, glob, json, os, shutil, socket, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--seconds", type=int, default=150)
ap.add_argument("--override"); ap.add_argument("--res", default="1920x1080")
ap.add_argument("--tag", default="boot")
ap.add_argument("--uefi", action="store_true"); ap.add_argument("--secureboot", action="store_true")
ap.add_argument("--usb", action="store_true")
ap.add_argument("--expect", action="append", default=[])
ap.add_argument("--meter-test", action="store_true")
ap.add_argument("--min-ink-label", type=int, default=150)
ap.add_argument("--no-net", action="store_true")
ap.add_argument("--root-script")
ap.add_argument("--wifi-test", action="store_true")
ap.add_argument("--pair-test")
ap.add_argument("--update-test", action="store_true")
ap.add_argument("--pin-fallback", action="store_true")
ap.add_argument("--stream-samples", type=int, default=0)
# the PC switcher: "steps" = at the first PIN screen press Ctrl+Alt+Shift+N three times (A -> B -> A
# -> B), each label and each new PC checked; "one" = only one PC online: N keeps it and says its name
ap.add_argument("--switch-test", choices=["steps", "one", "real"])
# "real" (the robot on production Lamina Link): after a line with --switch-after (and once
# --switch-need has been seen), press N twice and note each label; no screenshots at all
ap.add_argument("--switch-after", default=None)
ap.add_argument("--switch-need", default=None)
ap.add_argument("--no-shots", action="store_true", help="never take a screenshot (numbers only)")
# the pointer test: 3 s into the stream, the tablet is moved to FX,FY (fractions of the screen) and
# left there, so the PC's pointer sits still on that spot
ap.add_argument("--mouse-park", default=None)
ap.add_argument("--net-late", type=float, default=0)
ap.add_argument("--persist", action="store_true", help="keep what the guest writes (no -snapshot): several boots in a row")
a = ap.parse_args()
if a.secureboot:
    a.uefi = True
os.makedirs(a.out, exist_ok=True)
P = lambda n: os.path.abspath(os.path.join(a.out, f"{a.tag}-{n}"))
qmp_path = P("qmp.sock")
if os.path.exists(qmp_path):
    os.remove(qmp_path)
xres, yres = a.res.split("x")
kvm = os.access("/dev/kvm", os.R_OK | os.W_OK)
fmt = "raw" if a.disk.endswith((".img", ".raw")) else "qcow2"

machine = ("q35" if a.uefi else "pc") + (",accel=kvm" if kvm else "") + (",smm=on" if a.secureboot else "")
cmd = ["qemu-system-x86_64", "-machine", machine, "-cpu", "host" if kvm else "max", "-smp", "2", "-m", "2048"]
if a.uefi:
    code = "/usr/share/OVMF/OVMF_CODE_4M.secboot.fd" if a.secureboot else "/usr/share/OVMF/OVMF_CODE_4M.fd"
    vars_src = "/usr/share/OVMF/OVMF_VARS_4M.ms.fd" if a.secureboot else "/usr/share/OVMF/OVMF_VARS_4M.fd"
    vars_copy = P("ovmf-vars.fd")
    shutil.copyfile(vars_src, vars_copy)
    cmd += ["-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={code}",
            "-drive", f"if=pflash,format=raw,unit=1,file={vars_copy}"]
    if a.secureboot:
        cmd += ["-global", "driver=cfi.pflash01,property=secure,value=on"]
cmd += ["-device", "qemu-xhci,id=xhci", "-device", "usb-tablet,bus=xhci.0"]
if a.usb:
    cmd += ["-drive", f"file={a.disk},if=none,id=stick,format={fmt},snapshot=on",
            "-device", "usb-storage,bus=xhci.0,drive=stick,bootindex=0,removable=on"]
else:
    cmd += ["-drive", f"file={a.disk},if=virtio,format={fmt}"] + ([] if a.persist else ["-snapshot"])
cmd += ["-nic", "none"] if a.no_net else ["-netdev", "user,id=n0", "-device", "e1000,netdev=n0,id=nic0"]
cmd += ["-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=64",
        "-audiodev", "none,id=snd0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd0",
        "-display", "none", "-qmp", f"unix:{qmp_path},server=on,wait=off",
        "-serial", f"file:{P('serial.log')}",
        "-device", "virtio-serial-pci",
        "-chardev", f"file,id=mk,path={P('markers.log')}",
        "-device", "virtserialport,chardev=mk,name=lamina.markers",
        "-chardev", f"file,id=jr,path={P('journal.log')}",
        "-device", "virtserialport,chardev=jr,name=lamina.journal"]
if a.override:
    cmd += ["-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(a.override)}"]
if a.root_script:
    cmd += ["-fw_cfg", f"name=opt/lamina/test-root.sh,file={os.path.abspath(a.root_script)}"]
print(" ".join(cmd), flush=True)
t0 = time.monotonic()
vm = subprocess.Popen(cmd)


def qmp():
    for _ in range(100):
        try:
            s = socket.socket(socket.AF_UNIX); s.connect(qmp_path); break
        except OSError:
            time.sleep(0.1)
    f = s.makefile("rw")
    f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
    return f


q = qmp()


def qcmd(obj):
    q.write(json.dumps(obj) + "\n"); q.flush()
    while True:
        r = json.loads(q.readline())
        if "return" in r or "error" in r:
            return r


exempt = set()     # screenshots that show our self-test video
wifi_shots = set() # screenshots of the Wi-Fi screen (its wordmark sits where the meter/label are checked)


def shot(name, video=False):
    if a.no_shots:
        return
    path = P(name + ".png")
    r = qcmd({"execute": "screendump", "arguments": {"filename": path, "format": "png"}})
    if video:
        exempt.add(os.path.basename(path))
    print(f"[{time.monotonic()-t0:6.1f}s] screenshot {path} {r.get('error', '')}", flush=True)


def hotkey(key):
    r = qcmd({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": k}
              for k in ("ctrl", "alt", "shift", key)], "hold-time": 150}})
    print(f"[{time.monotonic()-t0:6.1f}s] sent Ctrl+Alt+Shift+{key.upper()} {r.get('error', '')}", flush=True)


def hotkey_meter():
    hotkey("l")


def press(qcode, shift=False):
    keys = ([{"type": "qcode", "data": "shift"}] if shift else []) + [{"type": "qcode", "data": qcode}]
    r = qcmd({"execute": "send-key", "arguments": {"keys": keys, "hold-time": 60}})
    if "error" in r:
        print(f"[{time.monotonic()-t0:6.1f}s] key {qcode}: {r['error']}", flush=True)
    time.sleep(0.12)


def type_text(text):
    for ch in text:
        if ch.isalpha():
            press(ch.lower(), shift=ch.isupper())
        elif ch.isdigit():
            press(ch)
        elif ch == "-":
            press("minus")
        else:
            raise ValueError(ch)
    print(f"[{time.monotonic()-t0:6.1f}s] typed {len(text)} characters", flush=True)


def markers_text():
    try:
        return open(P("markers.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def wait_marker(text, after=0, timeout=60.0):
    """wait until TEXT has appeared more than AFTER times; True if it did"""
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        if markers_text().count(text) > after:
            return True
        time.sleep(0.2)
    print(f"[{time.monotonic()-t0:6.1f}s] marker {text!r} not seen in {timeout:.0f} s", flush=True)
    return False


def wifi_shot(name):
    shot(name)
    wifi_shots.add(os.path.basename(P(name + ".png")))


def last_list():
    lines = [l for l in markers_text().splitlines() if "wifi list:" in l]
    return lines[-1] if lines else ""


def read_pattern(png):
    """the 3x3 squares of the pattern screen, read from a screenshot: '1' = white, '0' = grey"""
    from PIL import Image
    img = Image.open(png).convert("RGB")
    s = min(img.width / 760, img.height / 475)
    ox, oy = (img.width - 760 * s) / 2, (img.height - 475 * s) / 2
    x0, y0, out = 380 - (3 * 34 + 2 * 14) // 2, 255 - (3 * 34 + 2 * 14) // 2, ""
    for i in range(9):
        cx = ox + (x0 + (i % 3) * 48 + 17) * s
        cy = oy + (y0 + (i // 3) * 48 + 17) * s
        out += "1" if sum(img.getpixel((int(cx), int(cy)))) > 600 else "0"
    return out


def pair_tests():
    # the pattern screen is up: read it like a person would, give it to the fake Lamina Host
    time.sleep(1.0)
    shot("pattern"); wifi_shots.add(os.path.basename(P("pattern.png")))
    pattern = read_pattern(P("pattern.png"))
    n = pattern.count("1")
    print(f"[{time.monotonic()-t0:6.1f}s] pattern read off the screen: {n} squares lit", flush=True)
    if not 3 <= n <= 6:
        print(f"[{time.monotonic()-t0:6.1f}s] BAD pattern {pattern!r} (3 to 6 squares must be lit)", flush=True)
    with open(os.path.join(a.pair_test, "pattern.txt"), "w") as f:
        f.write(pattern)
    if wait_marker("pair: Lamina Host says", 0, 60):
        time.sleep(1.0); shot("pattern-after"); wifi_shots.add(os.path.basename(P("pattern-after.png")))
    # the hidden fallback: Ctrl+Alt+Shift+P -> the classic PIN screen
    n_pin = markers_text().count("pin ")
    hotkey("p")
    if wait_marker("pin ", n_pin, 90):
        time.sleep(2.0); shot("pin-fallback")


switch_log = []


def switch_press(want_label, want_connect, shot_name):
    """Ctrl+Alt+Shift+N once: the label must name WANT_LABEL; then the Lamina connects to that PC"""
    n_lab = markers_text().count(f"label shown: {want_label}")
    n_con = markers_text().count(want_connect)
    t = time.monotonic()
    hotkey("n")
    ok_lab = wait_marker(f"label shown: {want_label}", n_lab, 10)
    t_lab = time.monotonic() - t
    if ok_lab:
        time.sleep(0.15); shot(shot_name + "-label")
    ok_con = True
    if want_connect:
        ok_con = wait_marker(want_connect, n_con, 40)
        if ok_con:
            time.sleep(3.0); shot(shot_name + "-pc")     # its PIN screen (the label has gone)
    row = f"N -> label {want_label!r} {'shown' if ok_lab else 'MISSING'} after {t_lab:.2f} s; " + \
          (f"connect {'ok' if ok_con else 'MISSING'}" if want_connect else "stays")
    switch_log.append(row)
    print(f"[{time.monotonic()-t0:6.1f}s] switch: {row}", flush=True)


def mouse_park():
    fx, fy = (float(v) for v in a.mouse_park.split(","))
    for k in range(3):                                   # a small move, then the spot: the pointer shows
        x, y = int(32767 * fx) + (40 if k == 0 else 0), int(32767 * fy)
        r = qcmd({"execute": "input-send-event", "arguments": {"events": [
            {"type": "abs", "data": {"axis": "x", "value": x}}, {"type": "abs", "data": {"axis": "y", "value": y}}]}})
        time.sleep(0.3)
    print(f"[{time.monotonic()-t0:6.1f}s] mouse parked at {fx:.2f},{fy:.2f} {r.get('error', '')}", flush=True)


def switch_real():
    """the real PCs: N twice; each label and how long it took, numbers only"""
    for k in range(2):
        n_lab = markers_text().count("label shown: ")
        t = time.monotonic()
        hotkey("n")
        ok = wait_marker("label shown: ", n_lab, 10)
        lines = [l for l in markers_text().splitlines() if "label shown: " in l]
        lab = lines[-1].split("label shown: ", 1)[1].split(" (status screen")[0] if ok and lines else ""
        switch_log.append(f"N {k + 1}: label {'shown' if ok else 'MISSING'} after {time.monotonic() - t:.2f} s ({len(lab)} characters)")
        print(f"[{time.monotonic()-t0:6.1f}s] switch: {switch_log[-1]}", flush=True)
        time.sleep(8.0)                                  # its connection (probe only) settles


def switch_tests():
    if a.switch_test == "real":
        return switch_real()
    if a.switch_test == "steps":
        switch_press("Cloud PC", "connect: Cloud PC at", "switch1")
        switch_press("CI PC A", "connect: CI PC A at", "switch2")
        switch_press("Cloud PC", "connect: Cloud PC at", "switch3")
    else:
        switch_press("CI PC A", "", "switch-one")
    time.sleep(2.0)


def wifi_tests():
    # 1. it came up by itself (no wired network); wait for the list to show our access point
    t = time.monotonic()
    while "Lamina Test" not in last_list() and time.monotonic() - t < 60:
        time.sleep(0.25)
    line = last_list()
    names = [n.split(" (")[0].strip() for n in line.split(": ", 2)[-1].split(" | ")] if ":" in line else []
    print(f"[{time.monotonic()-t0:6.1f}s] networks on screen: {names}", flush=True)
    time.sleep(1.0); wifi_shot("list")
    idx = names.index("Lamina Test") if "Lamina Test" in names else 0
    for _ in range(idx):
        press("down")
    # 2. a wrong password: refused, and nothing is saved
    n_fail = markers_text().count("wifi: failed")
    type_text("wrongpass1"); time.sleep(0.8); wifi_shot("typing")
    press("ret")
    if wait_marker("wifi: failed", n_fail, 75):
        wait_marker("wifi drawn: Wrong password", 0, 5); time.sleep(0.5); wifi_shot("wrong")
    # 3. the right one: joins, says so, closes by itself
    n_ok = markers_text().count("wifi: connected")
    type_text("lamina-wifi-7"); time.sleep(0.5)
    press("ret")
    if wait_marker("wifi: connected", n_ok, 75):
        wait_marker("wifi drawn: Connected", 0, 3); time.sleep(0.2); wifi_shot("connected")
        wait_marker("wifi screen closed (connected)", 0, 10); time.sleep(1.5); shot("after-wifi")
    # 4. Ctrl+Alt+Shift+W brings it back (the network now shows as connected); Esc closes it
    n_shown = markers_text().count("wifi screen shown")
    n_list = markers_text().count("wifi list:")
    hotkey("w")
    if wait_marker("wifi screen shown", n_shown, 10):
        wait_marker("wifi list:", n_list, 30); time.sleep(1.0); wifi_shot("hotkey")
        press("esc")
        wait_marker("wifi screen closed (Esc)", 0, 10); time.sleep(1.5); shot("closed-wifi")


timeline, seen, last_periodic = [], 0, 0.0
want = [("splash shown", "connecting"), ("pin ", "pin"), ("paired", "paired"), ("streaming", "streaming"),
        ("update note shown", "updated")]
taken = set()
in_selftest, selftest_grace, selftest_shot_due = False, 0.0, None
meter_shots = []
pending = []       # [due, what]: what = ("shot", name) | ("key",) ; postponed while the self-test plays
if a.net_late:
    print(f"[{time.monotonic()-t0:6.1f}s] network cable out: {qcmd({'execute': 'set_link', 'arguments': {'name': 'nic0', 'up': False}})}", flush=True)

    def net_in():
        r = qcmd({"execute": "set_link", "arguments": {"name": "nic0", "up": True}})
        print(f"[{time.monotonic()-t0:6.1f}s] network cable in {r.get('error', '')}", flush=True)

    pending.append([a.net_late, net_in])


def meter_on_shot():
    shot("meter-on"); meter_shots.append("meter-on")


def label_shot():
    shot("label"); meter_shots.append("label")


def marker_count(text):
    try:
        return open(P("markers.log"), encoding="utf-8", errors="replace").read().count(text)
    except OSError:
        return 0


def hotkey_tests():
    # one sequence with real waits: each screenshot must come after the guest saw its key
    hotkey_meter(); time.sleep(2.5); meter_on_shot()
    hotkey_meter(); time.sleep(2.5); shot("meter-system")            # v0.7.8: the system page
    hotkey_meter(); time.sleep(2.5); shot("meter-off")
    n0 = marker_count("label shown")
    hotkey("s")                                        # the label shows for one second
    t_key = time.monotonic()
    while marker_count("label shown") == n0 and time.monotonic() - t_key < 3.0:
        time.sleep(0.05)                               # wait until the guest says it drew it
    time.sleep(0.15); label_shot()
    time.sleep(4.0); shot("label-gone")


if a.stream_samples:
    want = [w for w in want if w[1] not in ("streaming", "paired")]   # never a picture of the PC's screen
samples, stream_t0, next_sample = [], None, 0.0


def sample_numbers(now):
    """screendump -> numbers -> the picture is deleted at once (privacy: numbers only)"""
    tmp = P("sample-tmp.png")
    r = qcmd({"execute": "screendump", "arguments": {"filename": tmp, "format": "png"}})
    try:
        from PIL import Image, ImageStat
        img = Image.open(tmp).convert("L")
        st = ImageStat.Stat(img)
        hist = img.histogram()
        dark = sum(hist[:16]) / (img.width * img.height)
        row = f"t+{now - stream_t0:6.1f}s size={img.width}x{img.height} mean={st.mean[0]:.1f} sd={st.stddev[0]:.1f} dark={dark:.3f}"
        img.close()
    except Exception as e:
        row = f"t+{now - stream_t0:6.1f}s no sample ({e} {r.get('error', '')})"
    finally:
        try:
            os.remove(tmp)
        except OSError:
            pass
    samples.append(row)
    print(f"[{now:6.1f}s] sample {row}", flush=True)


end = t0 + a.seconds
while time.monotonic() < end and vm.poll() is None:
    time.sleep(0.25)
    now = time.monotonic() - t0
    try:
        lines = open(P("markers.log"), encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        lines = []
    for line in lines[seen:]:
        timeline.append(f"host+{now:6.1f}s  {line}")
        print(timeline[-1], flush=True)
        if "selftest start" in line:
            in_selftest, selftest_shot_due = True, now + 5.0
        if "selftest done" in line:
            in_selftest, selftest_grace = False, now + 3.0
        for key, name in want:
            if key in line and name not in taken:
                taken.add(name)
                d = now + (6.0 if name == "streaming" else 0.8 if name == "updated" else 2.0)    # let the frame settle
                pending.append([d, lambda n=name: shot(n)])
                if name == "pin" and a.meter_test:
                    pending += [[d + 0.2, hotkey_tests]]
        if a.pin_fallback and "pattern drawn: Copy this pattern" in line and "pinfb" not in taken:
            taken.add("pinfb")
            pending.append([now + 2.0, lambda: hotkey("p")])
        if a.stream_samples and stream_t0 is None and line.rstrip().endswith(" streaming"):
            stream_t0, next_sample = now, now + 3.0
            if a.mouse_park:
                pending.append([now + 3.0, mouse_park])
        if a.switch_test == "real" and a.switch_after and a.switch_after in line and "switch" not in taken \
                and (not a.switch_need or a.switch_need in markers_text()):
            taken.add("switch")
            pending.append([now + 3.0, switch_tests])
        if a.switch_test in ("steps", "one") and line.rstrip().split(" ")[-2:-1] == ["pin"] and "switch" not in taken:
            taken.add("switch")
            pending.append([now + 2.5, switch_tests])
        if a.pair_test and "pattern drawn: Copy this pattern" in line and "pattern" not in taken:
            taken.add("pattern")
            pending.append([now + 0.3, pair_tests])
        if a.wifi_test and "wifi screen shown (no network)" in line and "wifi" not in taken:
            taken.add("wifi")
            pending.append([now + 0.5, wifi_tests])
    seen = len(lines)
    pending.sort(key=lambda p: p[0])
    now = time.monotonic() - t0
    if in_selftest or now < selftest_grace:
        for p in pending:
            p[0] += 0.25           # our screens come back after the self-test
    while pending and now >= pending[0][0]:
        pending.pop(0)[1]()
    if selftest_shot_due is not None and now >= selftest_shot_due:
        selftest_shot_due = None
        shot("selftest-video", video=True)
    if stream_t0 is not None:
        if now >= next_sample:
            next_sample = now + 5.0
            sample_numbers(now)
        if now - stream_t0 >= a.stream_samples:
            break
        continue
    if now - last_periodic >= 20 and not a.wifi_test and not a.pair_test and not a.update_test and not a.stream_samples \
            and not a.switch_test:
        last_periodic = now
        video = in_selftest or now < selftest_grace
        shot(("selftest-" if video else "") + f"t{int(now):03d}", video=video)
dead = vm.poll() is not None
if not a.stream_samples:
    shot("final")
else:
    open(P("samples.txt"), "w").write("\n".join(samples) + "\n")
try:
    qcmd({"execute": "quit"})
except Exception:
    pass
try:
    vm.wait(timeout=30)
except subprocess.TimeoutExpired:
    vm.kill()
open(P("timeline.txt"), "w").write("\n".join(timeline) + "\n")

# ------------------------------------------------------------------ checks
from PIL import Image
BG = (0x2C, 0x2D, 0x30)
bad, notes = [], []
for f in sorted(glob.glob(P("*.png"))):
    base = os.path.basename(f)
    img = Image.open(f).convert("RGB")
    n = img.width * img.height
    if base in exempt:
        print(f"vid {base}: self-test video (exempt)", flush=True)
        continue
    if base in wifi_shots:
        colours = img.getcolors(maxcolors=1 << 22) or []
        top_count, top_rgb = max(colours) if colours else (n, (0, 0, 0))
        ink = n - top_count
        ok = top_rgb == BG and ink > n * 0.01        # graphite, with the list drawn on it
        print(f"{'ok ' if ok else 'BAD'} {base}: Wi-Fi screen, dominant #{'%02x%02x%02x' % top_rgb}, ink {ink}", flush=True)
        if not ok:
            bad.append(base + " (not our Wi-Fi screen)")
        continue
    colours = img.getcolors(maxcolors=1 << 22) or []
    top_count, top_rgb = max(colours) if colours else (n, (0, 0, 0))
    ours = top_rgb == BG and len(colours) >= 3 and top_count / n < 0.999
    # the lag meter lives in the top-left corner: empty unless it was switched on
    corner = img.crop((0, 0, int(img.width * 0.3), int(img.height * 0.35)))
    ink = sum(c for c, rgb in (corner.getcolors(maxcolors=1 << 22) or []) if rgb != BG)
    meter_ok = ink > 300 if base.endswith(("meter-on.png", "meter-system.png")) else ink == 0
    # the pacing label lives top centre: there only for a second after Ctrl+Alt+Shift+S
    top = img.crop((int(img.width * 0.35), int(img.height * 0.03), int(img.width * 0.65), int(img.height * 0.16)))
    lab = sum(c for c, rgb in (top.getcolors(maxcolors=1 << 22) or []) if rgb != BG)
    label_ok = lab > a.min_ink_label if base.endswith("-label.png") else lab == 0
    print(f"{'ok ' if ours and meter_ok and label_ok else 'BAD'} {base}: dominant #{'%02x%02x%02x' % top_rgb} "
          f"{top_count / n:.1%}, {len(colours)} colours, meter corner ink {ink}, label ink {lab}", flush=True)
    if not ours:
        bad.append(base + " (not our screen)")
    elif not meter_ok:
        bad.append(base + (" (lag meter missing)" if base.endswith(("meter-on.png", "meter-system.png")) else " (lag meter showing)"))
    elif not label_ok and base.endswith("-label.png"):
        # information only for now (v0.3): the owner checks the hotkey live
        print(f"INFO {base}: pacing label not visible in the screenshot", flush=True)
    elif not label_ok:
        bad.append(base + " (pacing label showing)")

text = open(P("markers.log"), encoding="utf-8", errors="replace").read() if os.path.exists(P("markers.log")) else ""
for e in a.expect:
    if e not in text:
        bad.append(f"marker never seen: {e!r}")
if a.meter_test and ("meter-on" not in meter_shots or "label" not in meter_shots):
    bad.append("lag meter / pacing label test never ran (no PIN screen)")
if a.pair_test and not any(b.endswith("-pattern.png") for b in wifi_shots):
    bad.append("pairing pattern test never ran (no pattern screen)")
if a.switch_test:
    open(P("switch.txt"), "w").write("\n".join(switch_log) + "\n")
    need = 3 if a.switch_test == "steps" else 2 if a.switch_test == "real" else 1
    if len(switch_log) < need or any("MISSING" in r for r in switch_log):
        bad.append(f"PC switcher: {switch_log or 'never ran (no PIN screen)'}")
if a.wifi_test and not any(b.endswith("-list.png") for b in wifi_shots):
    bad.append("Wi-Fi screen test never ran (the screen did not come up by itself)")
if dead:
    bad.append("QEMU exited early")
if a.stream_samples and not samples:
    bad.append("the stream never started (no samples)")

summary = [l for l in text.splitlines() if any(k in l for k in ("display:", "audio:", "stats ", "selftest", "video", "lag meter", "config:", "pacing", "wifi", "update", "layer:", "guard:", "version:"))]
open(P("summary.txt"), "w").write("\n".join(summary) + "\n")
print("---- summary\n" + "\n".join(summary), flush=True)
if bad:
    print("FAIL: " + "; ".join(bad), flush=True)
    sys.exit(1)
print("done", flush=True)
