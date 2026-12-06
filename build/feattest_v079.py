#!/usr/bin/env python3
"""feattest_v079.py: the stream features of v0.7.9 in one VM boot, against a real Sunshine on the runner
(Lamina Host for Linux, build/ci_sunshine.sh) over a throwaway Lamina Link, like feattest.py.

  1. Wi-Fi scan pauses: every 6 s for 60 s the line holds everything (both ways) for 250 ms and lets it
     go, nothing lost (build/feat_test_root.sh "pause"). The bitrate must hold: no step down, and
     the stats line's rate stays at least 90 % of where it was.
  2. loss bursts: three bursts of 6 % loss for 2 s ("loss"). The last good picture is held from the
     first lost frame until a clean key frame (marked, with how long), and no broken picture is
     shown: screenshots every 0.25 s through the bursts are compared with one from before, block by
     block (16 x 16, luma), the clock's own square left out; a broken picture changes blocks all over.
  3. touch: a touchscreen in the VM (multitouch, INPUT_PROP_DIRECT) taps at two places; on the runner
     Sunshine's own input devices must report the same places (normalised, within 3 %) and a press
     and a release for each tap, as real touch or as an absolute mouse.

usage: feattest_v079.py DISK OUTDIR --override FILE
Screenshots are of StreamOS showing the runner's virtual screen (a clock) only; the comparison keeps
numbers, and no screenshot is kept."""
import argparse, fcntl, glob, json, os, re, select, struct, subprocess, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from featvm import VM  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--override", required=True)
a = ap.parse_args()
res, bad = {"checks": {}}, []


def check(name, ok, detail=""):
    res["checks"][name] = {"ok": bool(ok), "detail": detail}
    print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)
    if not ok:
        bad.append(name)


def rates(lines):
    return [int(x) for x in re.findall(r"bitrate=(\d+)", "\n".join(lines))]


def ppm(path):
    """(w, h, rgb bytes) of a binary PPM (QMP screendump's default format)"""
    b = open(path, "rb").read()
    m = re.match(rb"P6\s+(\d+)\s+(\d+)\s+(\d+)\s", b)
    w, h = int(m.group(1)), int(m.group(2))
    return w, h, b[m.end():m.end() + w * h * 3]


def blocks(w, h, px, skip):
    """mean luma of each 16 x 16 block (every 4th pixel of every 4th row)"""
    out = {}
    for by in range(0, h - 15, 16):
        for bx in range(0, w - 15, 16):
            if skip(bx, by):
                continue
            s = 0
            for r in range(by, by + 16, 4):
                for c in range(bx, bx + 16, 4):
                    i = (r * w + c) * 3
                    s += (px[i] * 77 + px[i + 1] * 150 + px[i + 2] * 29) >> 8
            out[(bx, by)] = s / 16
    return out


def dump(name):
    fn = vm.p(name + ".ppm")
    vm.qmp("screendump", filename=fn)
    return fn


vm = VM(a.disk, a.out, "v079", a.override, "build/feat_test_root.sh", res="1280x720")
try:
    st = vm.wait("streaming", 0, 300)
    check("stream started", st is not None, vm.last("stream: connected"))
    if st is None:
        raise SystemExit(1)
    time.sleep(25)                                         # past the start's own settling

    # ------------------------------------------------------------ 1. Wi-Fi scan pauses
    n_stats = vm.count("stats stream")
    before = rates(vm.lines_after("stats stream", max(0, n_stats - 3)))
    start_rate = min(before) if before else 0
    n_steps = len([l for l in vm.markers().splitlines() if re.search(r"bitrate: \d+ -> \d+ kbps", l)])
    n_scan = vm.count("is not a clogged line")
    for i in range(10):
        vm.send("pause 250")
        time.sleep(6)
    time.sleep(6)
    after = rates(vm.lines_after("stats stream", n_stats))
    steps = [l for l in vm.markers().splitlines() if re.search(r"bitrate: \d+ -> \d+ kbps", l)][n_steps:]
    downs = [l for l in steps if int(re.search(r"bitrate: (\d+) -> (\d+)", l).group(2)) < int(re.search(r"bitrate: (\d+) ->", l).group(1))]
    res["scan"] = {"rate_before_kbps": start_rate, "rates_during_kbps": after, "changes": [l.split("bitrate: ", 1)[-1] for l in steps]}
    check("scan pauses: no step down", not downs, "; ".join(l.split("bitrate: ", 1)[-1] for l in downs[:3]))
    check("scan pauses: the rate holds (>= 90 % of before)", bool(after) and min(after) >= 0.9 * start_rate,
          f"before {start_rate} kbps, lowest during {min(after) if after else None} kbps")
    check("scan pauses: seen as scans, not a clogged line", vm.count("is not a clogged line") > n_scan, vm.last("is not a clogged line").split("LAMINA ", 1)[-1])

    # ------------------------------------------------------------ 2. loss bursts
    w, h, px0 = ppm(dump("before-loss"))
    clock = lambda bx, by: 420 <= bx <= 860 and 140 <= by <= 580     # xclock at 400x400+440+160
    ref = blocks(w, h, px0, clock)
    n_hold, n_clean = vm.count("the last good picture stays until a clean key frame"), vm.count("clean key frame: the picture moves again")
    n_loss_stats = vm.count("stats stream")
    worst, shots = 0.0, 0
    for burst in range(3):
        vm.send("loss 6 2")
        t_end = time.monotonic() + 6
        while time.monotonic() < t_end:
            try:
                w2, h2, px = ppm(dump("probe"))
            except (OSError, AttributeError):
                continue
            if (w2, h2) != (w, h):
                continue
            cur = blocks(w, h, px, clock)
            changed = sum(1 for k, v in ref.items() if abs(cur.get(k, v) - v) > 40) / max(1, len(ref))
            worst = max(worst, changed)
            shots += 1
            time.sleep(0.25)
        time.sleep(2)
    holds = vm.lines_after("the last good picture stays until a clean key frame", n_hold)
    cleans = vm.lines_after("clean key frame: the picture moves again", n_clean)
    held = [float(x) for x in re.findall(r"held (\d+) ms", "\n".join(cleans))]
    lost = sum(int(x) for x in re.findall(r"frames_lost=(\d+)", "\n".join(vm.lines_after("stats stream", n_loss_stats))))
    res["loss"] = {"frames_lost": lost, "holds": len(holds), "held_ms": held, "probe_shots": shots, "worst_changed_blocks": round(worst, 4)}
    # frames were lost; recovered either by the stream's own key frame (the next frame the decoder
    # gets is an IDR: a PC without reference frame invalidation, like this one) or, when the PC
    # sends on from an older frame, by holding the last good picture until a clean key frame
    check("loss bursts: frames were lost", lost > 0, f"{lost} frames lost")
    check("loss bursts: every hold ended with a clean key frame within 3 s", len(cleans) >= len(holds) and max(held or [0]) < 3000,
          f"{len(holds)} holds (reference-frame recoveries), held {held} ms")
    check("loss bursts: no broken picture on screen (luma blocks outside the clock)", worst < 0.02,
          f"{shots} screenshots, at most {worst * 100:.2f} % of blocks changed")

    # ------------------------------------------------------------ 3. touch
    # the runner's Sunshine input devices (made at the stream's start; a touchscreen at the first
    # touch): one tap first, then watch them all while tapping
    EVIOCGABS = lambda code: 0x80184540 + code
    vm.send("tap 0.5 0.5")
    time.sleep(3)
    devs = {}
    for d in sorted(glob.glob("/sys/class/input/event*/device/name")):
        name = open(d).read().strip()
        if re.search(r"passthrough|sunshine|inputtino|touch", name, re.I):
            ev = "/dev/input/" + d.split("/")[4]
            try:
                fd = os.open(ev, os.O_RDONLY | os.O_NONBLOCK)
            except OSError as e:
                print("cannot open", ev, e); continue
            rng = {}
            for code in (0x00, 0x01, 0x35, 0x36):
                try:
                    buf = bytearray(24); fcntl.ioctl(fd, EVIOCGABS(code), buf)
                    _, mn, mx, _, _, _ = struct.unpack("6i", buf); rng[code] = (mn, mx)
                except OSError:
                    pass
            devs[fd] = (name, rng)
    res["host_input_devices"] = [n for n, _ in devs.values()]
    check("touch: the VM has a touchscreen the engine took", vm.wait("touch: ", 0, 20) is not None, vm.last("touch: ").split("LAMINA ", 1)[-1])
    seen = []
    for (tx, ty) in ((0.25, 0.75), (0.75, 0.25)):
        got = {"x": None, "y": None, "down": 0, "up": 0}
        vm.send(f"tap {tx} {ty}")
        t_end = time.monotonic() + 3
        while time.monotonic() < t_end:
            r, _, _ = select.select(list(devs), [], [], 0.1)
            for fd in r:
                name, rng = devs[fd]
                try:
                    data = os.read(fd, 24 * 64)
                except OSError:
                    continue
                for i in range(0, len(data) - 23, 24):
                    _, _, typ, code, val = struct.unpack_from("qqHHi", data, i)
                    if typ == 3 and code in rng:
                        mn, mx = rng[code]
                        v = (val - mn) / max(1, mx - mn)
                        if code in (0x00, 0x35): got["x"] = round(v, 4)
                        if code in (0x01, 0x36): got["y"] = round(v, 4)
                    elif typ == 1 and code in (0x110, 0x14A):       # BTN_LEFT, BTN_TOUCH
                        got["down" if val else "up"] += 1
                    elif typ == 3 and code == 0x39:                 # ABS_MT_TRACKING_ID
                        got["down" if val >= 0 else "up"] += 1
        seen.append({"tap": [tx, ty], **got})
        time.sleep(1)
    res["touch"] = seen
    ok = all(s["x"] is not None and s["y"] is not None and abs(s["x"] - s["tap"][0]) <= 0.03 and abs(s["y"] - s["tap"][1]) <= 0.03
             and s["down"] >= 1 and s["up"] >= 1 for s in seen)
    check("touch: the PC gets each tap where it was, pressed and released", ok, json.dumps(seen))

    # ------------------------------------------------------------ 4. sharpen when still (v0.7.11)
    # dense text appears on the PC's screen (an xterm), then nothing moves: the Lamina's picture of
    # it 0.2 s later (before the PC's sharpen at 0.3 s) and 1.5 s later, each against the PC's own
    # screen (xwd), as SSIM and PSNR on the text's luma; and what the PC's Sunshine says it sent
    sun_log = "work/sunshine/sunshine.log"
    n_sharp = open(sun_log, errors="replace").read().count("Lamina: sharpen:") if os.path.exists(sun_log) else 0
    try:
        os.remove("/tmp/lamina-redraw")
    except OSError:
        pass
    term = subprocess.Popen(["sudo", "-u", os.environ.get("SUDO_USER", "runner"), "env", "DISPLAY=:99", "xterm", "-geometry", "110x30+20+20",
                             "-fa", "Monospace", "-fs", "10", "-e", "sh", "-c",
                             "cat /etc/services; while [ ! -e /tmp/lamina-redraw ]; do sleep 0.02; done; clear; tac /etc/services | head -40; sleep 600"])
    time.sleep(4)                                   # the xterm is up and still
    open("/tmp/lamina-redraw", "w").close()         # the text changes now, then nothing moves
    t_text = time.monotonic()
    time.sleep(0.22)
    shots_q = {}
    shots_q["before"] = ppm(dump("text-before"))
    while time.monotonic() - t_text < 1.5:
        time.sleep(0.05)
    shots_q["after"] = ppm(dump("text-after"))
    ref_err = ""
    for cmd in ("import -display :99 -window root -depth 8 ppm:{f}", "xwd -display :99 -root -silent | convert xwd:- -depth 8 ppm:{f}"):
        r = subprocess.run("sudo -u ${SUDO_USER:-runner} sh -c '" + cmd.format(f=vm.p("text-ref.ppm")) + "'", shell=True, capture_output=True, text=True)
        try:
            rw, rh, rpx = ppm(vm.p("text-ref.ppm"))
            ref_err = ""
            break
        except (OSError, AttributeError) as e:
            ref_err = f"{cmd.split()[0]}: rc {r.returncode} {r.stderr.strip()[:120]} ({type(e).__name__})"
    print("reference:", ref_err or "captured", flush=True)

    def luma_region(w, px, x0, y0, x1, y1):
        return [[(px[(y * w + x) * 3] * 77 + px[(y * w + x) * 3 + 1] * 150 + px[(y * w + x) * 3 + 2] * 29) >> 8
                 for x in range(x0, x1)] for y in range(y0, y1)]

    def ssim_psnr(a, b):
        import math
        n = len(a) * len(a[0])
        fa = [v for row in a for v in row]
        fb = [v for row in b for v in row]
        ma, mb = sum(fa) / n, sum(fb) / n
        va = sum((v - ma) ** 2 for v in fa) / n
        vb = sum((v - mb) ** 2 for v in fb) / n
        cov = sum((x - ma) * (y - mb) for x, y in zip(fa, fb)) / n
        c1, c2 = (0.01 * 255) ** 2, (0.03 * 255) ** 2
        ssim = ((2 * ma * mb + c1) * (2 * cov + c2)) / ((ma * ma + mb * mb + c1) * (va + vb + c2))
        mse = sum((x - y) ** 2 for x, y in zip(fa, fb)) / n
        return round(ssim, 4), round(10 * math.log10(255 * 255 / mse), 2) if mse > 0 else 99.0

    time.sleep(1)
    sharp_lines = (open(sun_log, errors="replace").read().split("Lamina: sharpen:")[1 + n_sharp:] if os.path.exists(sun_log) else [])
    kb = [int(x) for x in re.findall(r"Kbps: (\d+) KB", "".join(sharp_lines))]
    check("sharpen: the PC sent one sharp refresh of the still text", len(kb) >= 1, f"{len(kb)} refresh(es), {kb} KB")
    q = {}
    if not ref_err:
        box = (40, 60, 680, 360)                      # text in the xterm, away from its frame
        ref = luma_region(rw, rpx, *box)
        for k, (w2, h2, px2) in shots_q.items():
            q[k] = ssim_psnr(luma_region(w2, px2, *box), ref)
        check("sharpen: the still text is no worse after it", q["after"][0] >= q["before"][0] - 0.002,
              f"SSIM {q['before'][0]} -> {q['after'][0]}, PSNR {q['before'][1]} -> {q['after'][1]} dB")
    res["sharpen"] = {"ssim_psnr_before": q.get("before"), "ssim_psnr_after": q.get("after"), "refresh_kb": kb, "reference": ref_err or "captured"}
    term.terminate()
    for n in ("text-before.ppm", "text-after.ppm", "text-ref.ppm"):
        try:
            os.remove(vm.p(n))
        except OSError:
            pass
finally:
    vm.stop()
    for n in ("before-loss.ppm", "probe.ppm"):                   # numbers only: no screenshot of the stream kept
        try:
            os.remove(vm.p(n))
        except OSError:
            pass
    json.dump(res, open(os.path.join(a.out, "v079-results.json"), "w"), indent=1)

print(json.dumps(res, indent=1))
if bad:
    raise SystemExit("FAILED: " + ", ".join(bad))
