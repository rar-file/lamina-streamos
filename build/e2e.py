#!/usr/bin/env python3
"""e2e.py: the whole path for real, from a GitHub runner: boot a StreamOS image, join Lamina Link,
pair with the real PC (the PC side accepts the PIN through Sunshine's API), stream, and put
network trouble on the VM's link with tc netem in phases. Run as root (netns, tc).

NUMBERS ONLY. The stream shows a real desktop, so this script takes no screenshots at all and
writes nothing but the guest's text logs (PINs redacted) and the per-phase numbers.

usage: sudo python3 e2e.py DISK OUTDIR --override FILE [--ns lam] [--dev veth-h]
                           [--phases base:45,delay:60,rest:20,loss:60,rest:20,rate:90,rest:45]
                           [--wait-stream 600]
"""
import argparse, json, os, re, signal, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--override", required=True)
ap.add_argument("--ns", default="lam"); ap.add_argument("--dev", default="veth-h")
ap.add_argument("--phases", default="base:45,delay:60,rest:20,loss:60,rest:20,rate:90,rest:45")
ap.add_argument("--wait-stream", type=int, default=600)
ap.add_argument("--res", default="1920x1080")
a = ap.parse_args()
os.makedirs(a.out, exist_ok=True)
P = lambda n: os.path.abspath(os.path.join(a.out, n))

TROUBLE = {   # what each phase puts on the PC -> VM direction (the stream)
    "base": None, "rest": None,
    "delay": "netem delay 80ms 20ms distribution normal",          # (a) +80 ms, +-20 ms jitter (netem reorders!)
    "longer": "netem delay 80ms",                                    # (a2) +80 ms, no jitter: a longer route
    # (a3) +80 ms +-20 ms jitter WITHOUT reordering: netem's documented way, a plain pfifo child
    "jitter": ["root handle 1: netem delay 80ms 20ms distribution normal", "parent 1:1 pfifo limit 10000"],
    # mild reordering: 3% of the packets overtake the rest by ~4 ms (what a real path might do)
    "reorder": "netem delay 4ms reorder 3% 50%",
    # (a4) +80 ms with Wi-Fi/4G-like jitter that keeps order: packets go out in bursts ("slots")
    # at random 5-35 ms intervals
    "slots": "netem delay 80ms slot 5ms 35ms",
    "loss": "netem loss 2%",                                         # (b) 2 % packet loss
    "rate": "tbf rate 6mbit burst 32kb latency 400ms",               # (c) 6 Mbit/s, deep queue (bufferbloat)
}
DESC = {"base": "no trouble", "rest": "trouble removed", "delay": "+80 ms delay, +-20 ms jitter", "longer": "+80 ms delay, no jitter",
        "jitter": "+80 +-20 ms, no reordering", "reorder": "3% of packets 4 ms out of order",
        "slots": "+80 ms, bursts every 5-35 ms",
        "loss": "2 % packet loss", "rate": "6 Mbit/s with a 400 ms queue"}


def tc(spec):
    subprocess.run(["tc", "qdisc", "del", "dev", a.dev, "root"], stderr=subprocess.DEVNULL)
    if isinstance(spec, list):                      # a qdisc tree: each item names its own parent
        for item in spec:
            subprocess.run(["tc", "qdisc", "add", "dev", a.dev] + item.split(), check=True)
    elif spec:
        subprocess.run(["tc", "qdisc", "add", "dev", a.dev, "root"] + spec.split(), check=True)


xres, yres = a.res.split("x")
cmd = ["ip", "netns", "exec", a.ns, "qemu-system-x86_64", "-machine", "pc,accel=kvm", "-cpu", "host", "-smp", "2",
       "-m", "2048", "-drive", f"file={a.disk},if=virtio,format=raw", "-snapshot",
       "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0",
       "-device", "qemu-xhci,id=xhci", "-device", "usb-tablet,bus=xhci.0",
       "-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=64", "-display", "none",
       "-audiodev", "none,id=snd0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd0",
       "-serial", f"file:{P('serial.log')}", "-device", "virtio-serial-pci",
       "-chardev", f"file,id=mk,path={P('markers.log')}", "-device", "virtserialport,chardev=mk,name=lamina.markers",
       "-chardev", f"file,id=jr,path={P('journal.log')}", "-device", "virtserialport,chardev=jr,name=lamina.journal",
       "-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(a.override)}"]
t0 = time.monotonic()
vm = subprocess.Popen(cmd)
timeline, seen = [], 0
PIN = re.compile(r"(?i)\b(pin)\s+\d{4}\b")


def now():
    return time.monotonic() - t0


def poll():
    """new guest marker lines, each stamped with host time"""
    global seen
    try:
        lines = open(P("markers.log"), encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        return []
    new = lines[seen:]
    seen = len(lines)
    out = []
    for l in new:
        l = PIN.sub(r"\1 ****", l)
        timeline.append((now(), l))
        print(f"host+{now():6.1f}s  {l}", flush=True)
        out.append(l)
    return out


def wait_for(text, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end and vm.poll() is None:
        if any(text in l for l in poll()):
            return True
        time.sleep(0.25)
    return False


phases = []
try:
    ok = wait_for("streaming", a.wait_stream)
    if not ok:
        print("FAIL: no stream within", a.wait_stream, "s", flush=True)
    else:
        for item in a.phases.split(","):
            name, secs = item.split(":")
            tc(TROUBLE[name])
            start = now()
            phases.append({"phase": name, "what": DESC[name], "start": start, "end": start + int(secs)})
            print(f"host+{start:6.1f}s  PHASE {name}: {DESC[name]} for {secs} s", flush=True)
            while now() < start + int(secs) and vm.poll() is None:
                poll()
                time.sleep(0.25)
        tc(None)
        time.sleep(6)
        poll()
finally:
    tc(None)
    vm.send_signal(signal.SIGTERM)
    try:
        vm.wait(timeout=20)
    except subprocess.TimeoutExpired:
        vm.kill()
    for f in ("markers.log", "journal.log", "serial.log"):        # no PINs in anything we keep
        try:
            s = open(P(f), encoding="utf-8", errors="replace").read()
            open(P(f), "w", encoding="utf-8").write(PIN.sub(r"\1 ****", s))
        except OSError:
            pass

# ------------------------------------------------------------------ numbers per phase
def kv(line):
    d = {}
    for k, v in re.findall(r"(\w+)=(~?[-\d.]+)", line):
        try:
            d[k] = float(v.lstrip("~"))
        except ValueError:
            pass
    return d


stats = [(t, kv(l)) for t, l in timeline if " stats stream " in f" {l} " or "stats stream mode=" in l]
steps = [(t, l.split("bitrate: ", 1)[1]) for t, l in timeline if "bitrate: " in l]
rows = []
for ph in phases:
    w = [d for t, d in stats if ph["start"] + 2 <= t <= ph["end"] + 2]      # stats lines cover the 5 s before them
    avg = lambda k: (sum(d.get(k, 0) for d in w) / len(w)) if w else float("nan")
    mx = lambda k: max((d.get(k, 0) for d in w), default=float("nan"))
    tot = lambda k: sum(d.get(k, 0) for d in w)
    rows.append({"phase": ph["phase"], "what": ph["what"], "seconds": round(ph["end"] - ph["start"]), "windows": len(w),
                 "bitrate_kbps": [int(d.get("bitrate", 0)) for d in w], "rtt_ms_avg": round(avg("rtt"), 1),
                 "rtt_ms_max": mx("rtt"), "rtt_base_ms": mx("rtt_base"), "buffer_ms_avg": round(avg("buffer"), 1),
                 "buffer_ms_max": mx("buffer"), "jitter_p95_avg": round(avg("jitter_p95"), 1), "fps_avg": round(avg("fps"), 1),
                 "late": tot("late"), "gaps": tot("gaps"), "loss_pct_max": mx("loss_pct"), "fec_recovered": tot("fec_recovered"),
                 "frames_lost": tot("frames_lost"), "withheld_corrupt": tot("withheld"), "idr_requests": tot("idr_requests"),
                 "decode_errors": tot("decode_errors"), "total_est_avg": round(avg("total_est"), 1),
                 "rx_kbps_avg": round(avg("rx_kbps"), 0), "udp_drops": tot("udp_drops"),
                 "render_ms_avg": round(avg("render"), 1)})
result = {"phases": rows, "bitrate_steps": [{"host_s": round(t, 1), "text": s} for t, s in steps],
          "stream_reached": bool(phases)}
json.dump(result, open(P("e2e-result.json"), "w"), indent=1)
with open(P("e2e-summary.txt"), "w") as f:
    f.write("phase   what                           s  win  bitrate (kbps, per 5 s)          rtt avg/max/base  buffer avg/max  jit95  late gaps  loss%max fec lost withheld idr  rx_kbps udp_drops render\n")
    for r in rows:
        f.write(f"{r['phase']:7} {r['what'][:30]:30} {r['seconds']:3} {r['windows']:3}  {str(r['bitrate_kbps'])[:32]:32} "
                f"{r['rtt_ms_avg']:5}/{r['rtt_ms_max']}/{r['rtt_base_ms']}  {r['buffer_ms_avg']}/{r['buffer_ms_max']}  "
                f"{r['jitter_p95_avg']}  {r['late']:.0f} {r['gaps']:.0f}  {r['loss_pct_max']} {r['fec_recovered']:.0f} "
                f"{r['frames_lost']:.0f} {r['withheld_corrupt']:.0f} {r['idr_requests']:.0f}  {r['rx_kbps_avg']} {r['udp_drops']:.0f} {r['render_ms_avg']}\n")
    f.write("\nbitrate steps:\n" + "".join(f"  host+{s['host_s']}s {s['text']}\n" for s in result["bitrate_steps"]))
print(open(P("e2e-summary.txt")).read(), flush=True)
sys.exit(0 if phases else 1)
