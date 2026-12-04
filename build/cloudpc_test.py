#!/usr/bin/env python3
"""cloudpc_test.py: our own cloud PC, proven in CI. A Linux Mint (Cinnamon) VM made by
cloudpc/lamina-cloudpc (Sunshine with software x264, no GPU; Lamina Host on a throwaway Lamina Link)
and a StreamOS VM that streams it over Lamina Link. The two VMs also share a LAN (a QEMU socket
network), like two machines in a data centre.

Numbers (honest; the runner's vCPUs are not a server's cores): Sunshine's CPU and the cloud PC's
CPU and memory (measured inside it, every 5 s) for a still desktop and for a moving picture; the
QEMU process of the cloud PC as the host sees it; the StreamOS lag meter's lines (round trip,
encode on the PC, transfer, decode ...).

usage: cloudpc_test.py STREAMOS_DISK OUTDIR --override FILE --cloudpc-cmd "CMD" --cloudpc-dir DIR
Writes OUTDIR/cloudpc-*.png (StreamOS's screen: the CI's Mint desktop), *.log, results.json.
"""
import argparse, json, os, re, shlex, socket, statistics, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--override", required=True)
ap.add_argument("--cloudpc-cmd", required=True, help="command that runs: lamina-cloudpc run NAME")
ap.add_argument("--cloudpc-dir", required=True, help="the cloud PC's folder (serial.log)")
ap.add_argument("--res", default="1280x720")
a = ap.parse_args()
os.makedirs(a.out, exist_ok=True)
P = lambda n: os.path.abspath(os.path.join(a.out, f"cloudpc-{n}"))
t0 = time.monotonic()
T = lambda: time.monotonic() - t0
log = lambda m: print(f"[{T():7.1f}s] {m}", flush=True)
SERIAL = os.path.join(a.cloudpc_dir, "cloudpc.log")       # the cloud PC's own log port (setup + numbers)


def serial():
    try:
        return open(SERIAL, encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def console():
    try:
        return open(os.path.join(a.cloudpc_dir, "serial.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def wait_for(get, text, timeout, after=0):
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        if get().count(text) > after:
            return True
        time.sleep(0.5)
    log(f"not seen in {timeout} s: {text!r}")
    return False


def proc_cpu(pid):
    f = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    return (int(f[11]) + int(f[12])) / os.sysconf("SC_CLK_TCK")


def proc_rss_mb(pid):
    for l in open(f"/proc/{pid}/status"):
        if l.startswith("VmRSS:"):
            return int(l.split()[1]) // 1024
    return 0


res = {"runner": {"nproc": os.cpu_count(), "mem_mb": os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") // 2**20}}
bad = []
# ------------------------------------------------------------------ the cloud PC
pc_qmp = P("pc-qmp.sock")
env = dict(os.environ, QEMU_EXTRA=f"-qmp unix:{pc_qmp},server=on,wait=off")
pc = subprocess.Popen(shlex.split(a.cloudpc_cmd), env=env)
log(f"cloud PC started (pid {pc.pid})")
ok = wait_for(serial, "setup: Sunshine answers", 900)
res["cloudpc_ready_s"] = round(T(), 1) if ok else None
inst = re.search(r"Sunshine installed in (\d+) s: (\S*)", serial())
res["sunshine"] = {"install_s": int(inst.group(1)), "version": inst.group(2)} if inst else None
if not ok:
    bad.append("the cloud PC never had Sunshine answering")
# the cloud PC idle, as the runner sees it (desktop up, nobody streaming)
c0, tc0 = proc_cpu(pc.pid), time.monotonic()
time.sleep(20)
res["host_view_idle"] = {"qemu_cpu_pct_of_one_core": round(100 * (proc_cpu(pc.pid) - c0) / (time.monotonic() - tc0)),
                         "qemu_rss_mb": proc_rss_mb(pc.pid)}

# ------------------------------------------------------------------ the Lamina (StreamOS VM)
xres, yres = a.res.split("x")
qmp = P("qmp.sock")
for f in (qmp,):
    if os.path.exists(f):
        os.remove(f)
cmd = ["qemu-system-x86_64", "-machine", "pc,accel=kvm", "-cpu", "host", "-smp", "1", "-m", "1536",
       "-drive", f"file={a.disk},if=virtio,format={'qcow2' if a.disk.endswith('.qcow2') else 'raw'}", "-snapshot",
       "-netdev", "user,id=n0", "-device", "e1000,netdev=n0",
       "-netdev", "socket,id=lan,connect=127.0.0.1:7701", "-device", "virtio-net-pci,netdev=lan,mac=52:54:00:77:00:20",
       "-device", "qemu-xhci,id=xhci", "-device", "usb-tablet,bus=xhci.0",
       "-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=64",
       "-audiodev", "none,id=snd0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd0",
       "-display", "none", "-qmp", f"unix:{qmp},server=on,wait=off", "-serial", f"file:{P('serial.log')}",
       "-device", "virtio-serial-pci",
       "-chardev", f"file,id=mk,path={P('markers.log')}", "-device", "virtserialport,chardev=mk,name=lamina.markers",
       "-chardev", f"file,id=jr,path={P('journal.log')}", "-device", "virtserialport,chardev=jr,name=lamina.journal",
       "-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(a.override)}",
       "-fw_cfg", f"name=opt/lamina/test-root.sh,file={os.path.abspath('build/lan_test_root.sh')}"]
lam = subprocess.Popen(cmd)


def markers():
    try:
        return open(P("markers.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def shot(name):
    try:
        s = socket.socket(socket.AF_UNIX); s.connect(qmp); f = s.makefile("rw")
        f.readline(); f.write('{"execute":"qmp_capabilities"}\n'); f.flush(); f.readline()
        f.write(json.dumps({"execute": "screendump", "arguments": {"filename": P(name + ".png"), "format": "png"}}) + "\n")
        f.flush(); f.readline(); s.close()
        log(f"screenshot {name}")
    except OSError as e:
        log(f"screenshot {name}: {e}")


try:
    ok = wait_for(markers, "streaming", 400)
    res["lamina_streaming_s"] = round(T(), 1) if ok else None
    res["path"] = [l.split("link: ", 1)[-1] for l in markers().splitlines() if "PC node" in l][-1:]
    if not ok:
        raise RuntimeError("the Lamina never streamed the cloud PC")
    time.sleep(5); shot("stream")
    phases = {}
    for ph in ("static", "motion"):
        if not wait_for(serial, f"phase {ph}", 120):
            bad.append(f"no {ph} phase"); continue
        n_stats = markers().count("stats stream")
        c0, tc0 = proc_cpu(pc.pid), time.monotonic()
        time.sleep(40)
        if ph == "motion":
            shot("stream-motion")
        host_cpu = round(100 * (proc_cpu(pc.pid) - c0) / (time.monotonic() - tc0))
        lines = [l for l in markers().splitlines() if "stats stream" in l][n_stats:]
        inside = [l for l in serial().splitlines() if "CLOUDPC" in l and " stats " in l][-7:]
        num = lambda key, src: [float(m.group(1)) for l in src for m in [re.search(rf"\b{key}=~?([0-9.]+)", l)] if m]
        med = lambda v: round(statistics.median(v), 1) if v else None
        phases[ph] = {
            "lamina_stats_lines": len(lines),
            "rtt_ms": med(num("rtt", lines)), "encode_on_pc_ms": med(num("host", lines)), "transfer_ms": med(num("xfer", lines)),
            "decode_ms": med(num("decode", lines)), "render_ms": med(num("render", lines)), "present_ms": med(num("present", lines)),
            "total_est_ms": med(num("total_est", lines)), "fps": med(num("fps", lines)), "rx_kbps": med(num("rx_kbps", lines)),
            "loss_pct": med(num("loss_pct", lines)), "bitrate_kbps": med(num("bitrate", lines)),
            "sunshine_cpu_pct_of_one_core": med(num("cpu_sunshine", inside)), "cloudpc_cpu_pct_of_one_core": med(num("cpu_total", inside)),
            "cloudpc_mem_used_mb": med(num("mem_used_mb", inside)),
            "host_view_qemu_cpu_pct_of_one_core": host_cpu, "host_view_qemu_rss_mb": proc_rss_mb(pc.pid)}
        log(f"phase {ph}: {json.dumps(phases[ph])}")
    res["phases"] = phases
    res["cloudpc_cpus"] = int(re.findall(r"stats cpus=(\d+)", serial())[-1]) if "stats cpus=" in serial() else None
except Exception as e:  # noqa: BLE001
    bad.append(f"{type(e).__name__}: {e}")
finally:
    for p in (lam, pc):
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=20)
            except subprocess.TimeoutExpired:
                p.kill()
    res["bad"] = bad
    open(os.path.join(a.out, "results.json"), "w").write(json.dumps(res, indent=1) + "\n")
    open(P("pc-log.txt"), "w").write(serial())
    open(P("pc-console.log"), "w").write(console())
    print(json.dumps(res, indent=1))
    print("FAIL: " + "; ".join(bad) if bad else "done", flush=True)
    sys.exit(1 if bad else 0)
