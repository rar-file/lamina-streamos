#!/usr/bin/env python3
"""feattest_net.py: the network and battery features of 4 Dec 2026, in one VM boot (same set-up as
feattest.py: a real Sunshine on the runner behind lamina-hostlink on a throwaway Lamina Link).

The VM has two network cards: "Wi-Fi" (preferred) on a slow line with a deep queue, like the owner's
(LAMINA_TEST_SHAPE_*; build/feat_test_root.sh), and "4G" (metered, mobile broadband's route metric).
  1. line check: before the first stream it must measure the bloated line (low grade) and the
     stream must start at, and stay under, what it set
  2. battery saver: battery 15 % -> saver on, bitrate and frame rate capped; idle -> dimmed; a key ->
     brightness back; mains -> saver off
  3. 4G backup: "Wi-Fi" unplugged mid-stream -> the stream must carry on over "4G" (the gap is
     measured), capped for data; "Wi-Fi" back -> back on it, cap lifted

usage: feattest_net.py DISK OUTDIR --override FILE"""
import argparse, json, os, re, subprocess, sys, time
from featvm import VM

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--override", required=True)
ap.add_argument("--pcap", default="", help="the capture of the control port (ctl_inject.py takes a stale packet from it)")
a = ap.parse_args()
res, bad = {}, []


def check(name, ok, detail=""):
    res.setdefault("checks", {})[name] = {"ok": bool(ok), "detail": detail}
    print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)
    if not ok:
        bad.append(name)


vm = VM(a.disk, a.out, "net", a.override, "build/feat_test_root.sh",
        nics=[("n0", "user", "e1000", "52:54:00:57:00:01"), ("n1", "user,net=10.0.3.0/24", "virtio-net-pci", "52:54:00:44:00:01")])
try:
    # ------------------------------------------------------------ 1. line check, then the stream
    lc = vm.wait("linecheck: down", 0, 240)
    check("line check ran before the first stream", lc is not None and vm.count("streaming") == 0, vm.last("linecheck: down"))
    m = re.search(r"down ([0-9.]+) Mbps, up ([0-9.]+) Mbps, round trip ([0-9.]+|None) ms idle, \+([0-9.]+|None) ms busy down, "
                  r"\+([0-9.]+|None) ms busy up, grade (\S+); start (\d+) kbps, ceiling (\d+) kbps", vm.last("linecheck: down"))
    if m:
        res["linecheck"] = dict(zip(("down_mbps", "up_mbps", "idle_rtt_ms", "bloat_down_ms", "bloat_up_ms", "grade", "start_kbps", "ceiling_kbps"),
                                    m.groups()))
    st = vm.wait("streaming", 0, 240)
    check("stream started", st is not None)
    started = vm.last("bitrate: network")
    res["stream_start"] = started.split("bitrate: ", 1)[-1]
    if m:
        # (under the screen's own ceiling: v0.7.10's 10 Mbps at 720p30 even when the line check allows 20)
        mx = re.search(r"max (\d+)", started)
        want = min(int(m.group(7)), int(mx.group(1))) if mx else int(m.group(7))
        check("the stream starts where the line check said", f"starting at {want} kbps" in started, started.split("LAMINA ", 1)[-1])
    time.sleep(20); vm.shot("stream")
    worst = max([int(x) for x in re.findall(r"bitrate=(\d+)", "\n".join(vm.lines_after("stats stream", 0)))] or [0])
    if m:
        check("never above the ceiling the line check set", worst <= int(m.group(8)) + 100, f"highest {worst} kbps")

    # ------------------------------------------------------------ 2. battery saver, dimming
    vm.key("shift")                                       # one input, so "idle since" is known
    n_lim = vm.count("stream: limits now")
    vm.send("battery 15 Discharging")
    saver = vm.wait("battery: 15% discharging, saver on", 0, 15)
    lim = vm.wait("stream: limits now", n_lim, 15)
    check("battery 15 %: saver on, stream limited", saver is not None and lim is not None, vm.last("stream: limits now").split("stream: ", 1)[-1])
    fps_switch = vm.wait(" -> 15 fps", 0, 30)
    check("battery saver: lower frame rate (at a still moment)", fps_switch is not None, vm.last(" fps").split("stream: ", 1)[-1])
    dim = vm.wait("battery: dimmed", 0, 60)
    check("idle on battery: dimmed", dim is not None, vm.last("battery: dimmed").split("battery: ", 1)[-1])
    t_key = time.monotonic()
    vm.key("shift")
    back = vm.wait("battery: brightness back", 0, 10)
    check("a key: brightness back", back is not None, f"{(back - t_key) * 1000:.0f} ms after the key" if back else "")
    res["undim_ms"] = round((back - t_key) * 1000) if back else None
    n_lim = vm.count("stream: limits now")
    vm.send("battery 60 Charging")
    off = vm.wait("saver off", 0, 15)
    check("on mains: saver off, limits lifted", off is not None and vm.wait("stream: limits now", n_lim, 15) is not None)
    time.sleep(10)

    # ------------------------------------------------------------ 3. 4G backup
    n_net, n_end, n_gap = vm.count("network: the stream now goes out on"), vm.count("stream: ended"), vm.count("nothing arriving")
    time.sleep(5)
    t_off = time.monotonic()
    vm.link("n0", False)                                  # Wi-Fi gone
    moved = vm.wait("network: the stream now goes out on", n_net, 30)
    check("Wi-Fi gone: the stream moves to 4G", moved is not None and "metered" in vm.last("network: the stream"),
          vm.last("network: the stream").split("network: ", 1)[-1])
    capped = vm.wait("cap_metered", 0, 20)
    time.sleep(25); vm.shot("on-4g")
    gaps = [float(x) for x in re.findall(r"video: ([0-9.]+) ms with nothing arriving", "\n".join(vm.lines_after("nothing arriving", n_gap)))]
    ended = vm.count("stream: ended") > n_end
    check("the stream survived the switch to 4G", not ended, f"longest gap {max(gaps) if gaps else 0:.0f} ms")
    res["4g"] = {"route_moved_s": round(moved - t_off, 1) if moved else None, "gaps_ms": gaps,
                 "capped": vm.last("cap_metered").split("bitrate: ", 1)[-1] if capped else None}
    check("on 4G: bitrate capped to save data", capped is not None)
    n_net, n_gap = vm.count("network: the stream now goes out on"), vm.count("nothing arriving")
    t_on = time.monotonic()
    vm.link("n0", True)                                   # Wi-Fi back
    back = vm.wait("network: the stream now goes out on", n_net, 60)
    check("Wi-Fi back: the stream moves back", back is not None and "metered" not in vm.last("network: the stream"),
          vm.last("network: the stream").split("network: ", 1)[-1])
    time.sleep(20)
    gaps2 = [float(x) for x in re.findall(r"video: ([0-9.]+) ms with nothing arriving", "\n".join(vm.lines_after("nothing arriving", n_gap)))]
    res["wifi_back"] = {"route_moved_s": round(back - t_on, 1) if back else None, "gaps_ms": gaps2}
    check("the stream survived the switch back", vm.count("stream: ended") == n_end)
    # ------------------------------------------------------------ 5. one stale control packet
    # (what ended the stream after a switch in runs 5 and 11): one control message of an earlier
    # connection, old key, into the running stream. Stock Sunshine ends the session; Lamina Host
    # (patch 0002) drops it and carries on.
    if a.pcap and os.path.exists(a.pcap):
        n_end2 = vm.count("stream: ended")
        r = subprocess.run([sys.executable, "build/ctl_inject.py", a.pcap], capture_output=True, text=True)
        print((r.stdout + r.stderr).strip(), flush=True)
        time.sleep(12)
        check("a stale control packet (an earlier connection's) does not end the stream",
              r.returncode == 0 and vm.count("stream: ended") == n_end2, (r.stdout or r.stderr).strip()[:120])
        # ... and a burst of them, as after a 4G -> Wi-Fi switch (run 16: 7 at once ended Lamina
        # Host 0002's first version, which allowed 5 in 10 s)
        n_end3 = vm.count("stream: ended")
        r = subprocess.run([sys.executable, "build/ctl_inject.py", a.pcap, "47999", "9"], capture_output=True, text=True)
        print((r.stdout + r.stderr).strip(), flush=True)
        time.sleep(12)
        check("a burst of 9 stale control packets does not end the stream",
              r.returncode == 0 and vm.count("stream: ended") == n_end3, (r.stdout or r.stderr).strip()[:120])
except Exception as e:  # noqa: BLE001
    bad.append(f"harness: {type(e).__name__}: {e}")
finally:
    vm.stop()
    res["bad"] = bad
    open(f"{a.out}/net-results.json", "w").write(json.dumps(res, indent=1) + "\n")
    print(json.dumps(res, indent=1))
    print("FAIL: " + "; ".join(bad) if bad else "done", flush=True)
    sys.exit(1 if bad else 0)
