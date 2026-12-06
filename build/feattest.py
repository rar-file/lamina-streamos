#!/usr/bin/env python3
"""feattest.py: the feature tests of 4 Dec 2026 in one VM boot, against a real Sunshine on the runner
(build/ci_sunshine.sh) reached over a throwaway Lamina Link (build/ci_headscale.sh) through
lamina-hostlink (Linux build) on the runner.

  1. join Lamina Link, pair (PIN, accepted on the runner), stream
  2. lid closed (a uinput lid in the VM, build/lid_test_root.sh): the PC must be told to lock and
     lock (lamina-hostlink -lock-cmd), the VM must suspend to RAM (QMP SUSPEND); lid opened
     (QMP system_wakeup): the picture must come back. Timed from the host side: wake -> first
     frame. Several cycles; the first sleeps longer than -lock-after (no second lock).
  3. switched off on Lamina Link (lamina-link-admin off): the VM must forget its keys, reach no PC,
     show a code; switched back on with that code (lamina-link-admin on): it must join again,
     pair again and stream.
  4. the Lamina vanishes (QEMU killed): the PC must lock itself after -lock-after.

usage: feattest.py DISK OUTDIR --override FILE --admin "CMD" --locks FILE --hostlink-log FILE
                   [--res 1280x720] [--cycles 3] [--long-sleep 30]
Writes OUTDIR/feat-*.png, -markers.log, -journal.log, -serial.log, -timeline.txt, results.json.
Screenshots show only StreamOS and the runner's virtual screen (a ticking clock), never a real desktop.
"""
import argparse, json, os, re, shlex, socket, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--override", required=True)
ap.add_argument("--admin", required=True, help="command that runs lamina-link-admin")
ap.add_argument("--locks", required=True, help="file lamina-hostlink's -lock-cmd appends to")
ap.add_argument("--hostlink-log", required=True)
ap.add_argument("--res", default="1280x720")
ap.add_argument("--cycles", type=int, default=3)
ap.add_argument("--long-sleep", type=int, default=30)
ap.add_argument("--root-script", default="build/feat_test_root.sh")
a = ap.parse_args()
os.makedirs(a.out, exist_ok=True)
P = lambda n: os.path.abspath(os.path.join(a.out, f"feat-{n}"))
for s in ("qmp.sock", "ctl.sock"):
    if os.path.exists(P(s)):
        os.remove(P(s))
xres, yres = a.res.split("x")
fmt = "raw" if a.disk.endswith((".img", ".raw")) else "qcow2"
cmd = ["qemu-system-x86_64", "-machine", "pc,accel=kvm", "-cpu", "host", "-smp", "2", "-m", "2048",
       "-global", "PIIX4_PM.disable_s3=0",
       "-device", "qemu-xhci,id=xhci", "-device", "usb-tablet,bus=xhci.0",
       "-drive", f"file={a.disk},if=virtio,format={fmt}", "-snapshot",
       "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0",   # (e1000 resets its link on every wake: +1.7 s)
       "-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=64",
       "-audiodev", "none,id=snd0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd0",
       "-display", "none", "-qmp", f"unix:{P('qmp.sock')},server=on,wait=off",
       "-serial", f"file:{P('serial.log')}",
       "-device", "virtio-serial-pci",
       "-chardev", f"file,id=mk,path={P('markers.log')}", "-device", "virtserialport,chardev=mk,name=lamina.markers",
       "-chardev", f"file,id=jr,path={P('journal.log')}", "-device", "virtserialport,chardev=jr,name=lamina.journal",
       "-chardev", f"socket,id=ctl,path={P('ctl.sock')},server=on,wait=off", "-device", "virtserialport,chardev=ctl,name=lamina.ctl",
       "-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(a.override)}",
       "-fw_cfg", f"name=opt/lamina/test-root.sh,file={os.path.abspath(a.root_script)}"]
print(" ".join(cmd), flush=True)
t0 = time.monotonic()
vm = subprocess.Popen(cmd)
T = lambda: time.monotonic() - t0


def log(msg):
    print(f"[{T():7.1f}s] {msg}", flush=True)


def connect(path):
    for _ in range(100):
        try:
            s = socket.socket(socket.AF_UNIX); s.connect(path); return s
        except OSError:
            time.sleep(0.1)
    raise SystemExit(f"cannot connect {path}")


q = connect(P("qmp.sock")).makefile("rw")
q.readline(); q.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); q.flush(); q.readline()
events = []


def qcmd(obj):
    q.write(json.dumps(obj) + "\n"); q.flush()
    while True:
        r = json.loads(q.readline())
        if "event" in r:
            events.append((T(), r["event"]))
            continue
        if "return" in r or "error" in r:
            return r


def wait_event(name, timeout):
    """QMP events arrive on the same socket: poll with a harmless command"""
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        if any(e == name for _, e in events):
            return True
        qcmd({"execute": "query-status"})
        time.sleep(0.1)
    return False


ctl = connect(P("ctl.sock"))


def lid(what):
    ctl.sendall(what.encode() + b"\n")
    log(f"lid {what}")


def markers():
    try:
        return open(P("markers.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def wait_marker(text, after=0, timeout=60.0, poll=0.02):
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        if markers().count(text) > after:
            return time.monotonic()
        if vm.poll() is not None:
            return None
        time.sleep(poll)
    log(f"marker {text!r} not seen in {timeout:.0f} s")
    return None


def last_marker(text):
    lines = [l for l in markers().splitlines() if text in l]
    return lines[-1] if lines else ""


def shot(name):
    r = qcmd({"execute": "screendump", "arguments": {"filename": P(name + ".png"), "format": "png"}})
    log(f"screenshot {name} {r.get('error', '')}")


def locks():
    try:
        return [l for l in open(a.locks).read().splitlines() if l.strip()]
    except OSError:
        return []


def hostlink_lines(text):
    try:
        return [l for l in open(a.hostlink_log, errors="replace").read().splitlines() if text in l]
    except OSError:
        return []


# v0.7.13: the override's LAMINA_TEST_LOST_RESUME (1: the retry keeps the launch key, any host;
# 2: a new key, the old client: Lamina Host's patch "a newer launch replaces a pending one")
LOST = ""
for _l in open(a.override, encoding="utf-8", errors="replace").read().splitlines():
    if _l.startswith("LAMINA_TEST_LOST_RESUME="):
        LOST = _l.split("=", 1)[1].strip()
LOST = "" if LOST in ("", "0") else LOST
LOST_KIND = "the same launch key after" if LOST == "1" else "a new launch key after"

res = {"cycles": [], "checks": {}}
bad = []


def check(name, ok, detail=""):
    res["checks"][name] = {"ok": bool(ok), "detail": detail}
    log(f"{'PASS' if ok else 'FAIL'} {name} {detail}")
    if not ok:
        bad.append(name)


try:
    # ---------------------------------------------------------------- 1. join, pair, stream
    t_s = wait_marker("streaming", 0, 300)
    check("stream over Lamina Link", t_s is not None, last_marker("connect:"))
    if t_s is None:
        raise RuntimeError("no stream")
    res["first_stream_s"] = round(t_s - t0, 1)
    time.sleep(15); shot("stream")

    # ---------------------------------------------------------------- 2. lid: lock + sleep + instant resume
    try:
        jr0 = len(open(P("journal.log"), encoding="utf-8", errors="replace").read())
    except OSError:
        jr0 = 0
    for i in range(a.cycles):
        n_told = markers().count("lid: told the PC")
        n_back = markers().count("power: picture back")
        n_lost = markers().count("first /resume's reply counts as lost")
        n_locks = len(locks())
        events.clear()
        t_close = time.monotonic()
        lid("close")
        suspended = wait_event("SUSPEND", 20)
        t_susp = time.monotonic()
        told = last_marker("lid: told the PC") if markers().count("lid: told the PC") > n_told else ""
        asleep = last_marker("lid: going to sleep")
        stay = ([a.long_sleep, 30] + [5] * 10)[i]           # a long sleep first (the usual case), then shorter
        time.sleep(stay)
        lock_lines = locks()[n_locks:]
        t_wake = time.monotonic()
        r = qcmd({"execute": "system_wakeup"})
        lid("open")
        # v0.7.13 (LAMINA_TEST_LOST_RESUME): the first /resume after the wake reaches the PC but its
        # reply counts as lost, as on the ThinkPad on 6 Dec (picture 13 s after the wake)
        # (the hook takes the first try only: when the network is slow after the wake, that try times
        # out by itself, nothing is made lost, and the retries keep its launch key; both are timed)
        t_lost = t_back = None
        t_end = time.monotonic() + 30
        while time.monotonic() < t_end and vm.poll() is None:
            m = markers()
            if LOST and t_lost is None and m.count("first /resume's reply counts as lost") > n_lost:
                t_lost = time.monotonic()
            if m.count("power: picture back") > n_back:
                t_back = time.monotonic()
                break
            time.sleep(0.02)
        cyc = {"suspended": suspended, "close_to_suspend_ms": round((t_susp - t_close) * 1000),
               "slept_s": stay, "told_pc": told.split("lid: ", 1)[-1] if told else "",
               "locks_while_closed": len(lock_lines), "wakeup": r.get("error", "ok"),
               "wake_to_picture_host_ms": round((t_back - t_wake) * 1000) if t_back else None,
               "answer_to_picture_ms": round((t_back - t_lost) * 1000) if (t_back and t_lost) else None,
               "guest": (last_marker("power: picture back").split("power: ", 1)[-1] if t_back else ""),
               "resume_detail": last_marker("power: resumed").split("power: ", 1)[-1],
               "asleep": asleep.split("lid: ", 1)[-1]}
        res["cycles"].append(cyc)
        log(f"cycle {i + 1}: {json.dumps(cyc)}")
        time.sleep(1.0); shot(f"resumed-{i + 1}")
        time.sleep(8)
    c = res["cycles"]
    check("lid closed -> VM suspended", all(x["suspended"] for x in c))
    check("lid closed -> PC told", all("locked" in x["told_pc"] for x in c), "; ".join(x["told_pc"] for x in c))
    check("lid closed -> PC locked exactly once per close", all(x["locks_while_closed"] == 1 for x in c),
          str([x["locks_while_closed"] for x in c]))
    check("lid opened -> picture back", all(x["wake_to_picture_host_ms"] is not None for x in c),
          str([x["wake_to_picture_host_ms"] for x in c]))
    if LOST:
        # v0.7.13: a lost /resume reply after the wake: the picture within 3 s of the PC's (lost)
        # answer, no RTSP reply that fails to decrypt, no failed RTSP handshake
        try:
            jr = open(P("journal.log"), encoding="utf-8", errors="replace").read()[jr0:]   # (the lid cycles only)
        except OSError:
            jr = ""
        hooked = [x["answer_to_picture_ms"] for x in c if x["answer_to_picture_ms"] is not None]
        check(f"lid opened, the first answered /resume reply lost ({LOST_KIND}): picture within 3 s of the PC's answer",
              len(hooked) >= 1 and all(v <= 3000 for v in hooked),
              f"answer -> picture {[x['answer_to_picture_ms'] for x in c]} ms (None: the first try timed out by itself); "
              f"wake -> picture {[x['wake_to_picture_host_ms'] for x in c]} ms")
        check("lid opened: no RTSP reply that fails to decrypt, no failed RTSP handshake",
              "Failed to decrypt RTSP response" not in jr and "stage RTSP handshake failed" not in jr,
              f"{jr.count('Failed to decrypt RTSP response')} decrypt failures, {jr.count('stage RTSP handshake failed')} failed handshakes")

    # ---------------------------------------------------------------- 3. switched off, and back on
    name = re.search(r"link: joining \S+ as (lamina-[0-9a-f]+)", markers())
    name = name.group(1) if name else ""
    out = subprocess.run(shlex.split(a.admin) + ["off", name], capture_output=True, text=True)
    log(f"admin off {name}: rc={out.returncode} {out.stdout.strip()} {out.stderr.strip()}")
    res["admin_off"] = out.stdout.strip() + " " + out.stderr.strip()
    t_off = time.monotonic()
    ok_off = wait_marker("link: keys forgotten", 0, 120)
    check("switched off: keys forgotten", ok_off is not None, f"{(ok_off - t_off):.1f} s after the command" if ok_off else "")
    res["switch_off_s"] = round(ok_off - t_off, 1) if ok_off else None
    check("switched off: lamina-stream reaches no PC", wait_marker("switched off: reaching no PC", 0, 30) is not None)
    code_t = wait_marker("code to switch it back on: ", 0, 90)
    code = re.findall(r"code to switch it back on: (\S+)", markers())
    check("switched off: code shown", bool(code), f"{len(code[-1])} characters" if code else "")
    time.sleep(3); shot("switched-off")
    n_stream = markers().count("streaming")
    time.sleep(20)
    check("switched off: no stream", markers().count("streaming") == n_stream)
    if code:
        n_paired = markers().count("paired")
        out = subprocess.run(shlex.split(a.admin) + ["on", code[-1]], capture_output=True, text=True)
        log(f"admin on: rc={out.returncode} {out.stdout.strip()} {out.stderr.strip()}")
        res["admin_on"] = out.stdout.strip() + " " + out.stderr.strip()
        t_on = time.monotonic()
        back = wait_marker("link: switched back on", 0, 90)
        check("switched back on", back is not None)
        again = wait_marker("streaming", n_stream, 240)
        check("switched back on: paired again and streaming", again is not None and markers().count("paired") > n_paired,
              f"{(again - t_on):.1f} s after the command" if again else "")
        if again:
            time.sleep(6); shot("stream-again")

    # ---------------------------------------------------------------- 4. the Lamina vanishes
    n_locks = len(locks())
    time.sleep(10)
    log("killing the VM (the Lamina vanishes)")
    vm.kill(); vm.wait()
    t_kill = time.monotonic()
    while time.monotonic() - t_kill < 40 and len(locks()) == n_locks:
        time.sleep(0.5)
    gone = len(locks()) > n_locks
    check("vanished -> PC locked", gone, f"{time.monotonic() - t_kill:.1f} s after the VM died" if gone else "")
    res["vanish_lock_s"] = round(time.monotonic() - t_kill, 1) if gone else None
except Exception as e:  # noqa: BLE001
    bad.append(f"harness: {type(e).__name__}: {e}")
    log(f"ERROR {e}")
finally:
    if vm.poll() is None:
        try:
            shot("final"); qcmd({"execute": "quit"})
        except Exception:  # noqa: BLE001
            pass
        try:
            vm.wait(timeout=20)
        except subprocess.TimeoutExpired:
            vm.kill()
    res["hostlink_lock_lines"] = hostlink_lines("lock:")
    res["bad"] = bad
    open(os.path.join(a.out, "results.json"), "w").write(json.dumps(res, indent=1) + "\n")
    open(P("timeline.txt"), "w").write(markers())
    print(json.dumps(res, indent=1))
    print("FAIL: " + "; ".join(bad) if bad else "done", flush=True)
    sys.exit(1 if bad else 0)
