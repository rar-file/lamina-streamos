#!/usr/bin/env python3
"""e2e_link.py: the stream over Lamina Link, end to end on one GitHub runner, and measured.
CI only; run as root (netns, tc, iptables, packet capture). NUMBERS ONLY: no screenshots.

  runner: throwaway Headscale, Sunshine (software x264, a moving test picture), lamina-hostlink
  netns "lam": the Lamina VM (tailscaled in the kernel, tailscale0 MTU 1280, lamina-stream)

What it measures (e2e-link-result.json, e2e-link-summary.txt):
  connect   boot -> Lamina Link joined -> the PC's node seen -> direct path -> first picture
  packets   per video packet size (1200 = ours, 1024 = moonlight's own cap for Link, 1392 = too
            big on purpose, the control that must show fragmentation): the VM's IP reassembly
            counters, tailscale0's average packet, the largest WireGuard packet on the wire and
            any fragments there, frames lost
  loss      FEC (Sunshine's default 20 %) against 0/1/3/5 % packet loss on the PC -> Lamina line
  path      round trips direct; UDP blocked (relay only, Tailscale's public DERP relays as in
            production): time until the relay carries the stream, its round trips; UDP back:
            time until direct again

usage: sudo python3 e2e_link.py DISK OUTDIR --override FILE [--ns lam] [--dev veth-h] [--res 1280x720]
"""
import argparse, json, os, re, signal, socket, struct, subprocess, sys, threading, time

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--override", required=True)
ap.add_argument("--ns", default="lam"); ap.add_argument("--dev", default="veth-h")
ap.add_argument("--res", default="1280x720")
ap.add_argument("--sizes", default="1200,1024,1392")
ap.add_argument("--losses", default="0,1,3,5")
ap.add_argument("--hold", type=int, default=30, help="seconds per measured phase")
ap.add_argument("--wait-stream", type=int, default=600)
a = ap.parse_args()
os.makedirs(a.out, exist_ok=True)
P = lambda n: os.path.abspath(os.path.join(a.out, n))
PIN = re.compile(r"(?i)\b(pin)\s+\d{4}\b")

def udp_probe():
    """can a UDP packet go from the Lamina's namespace to the runner and back (a direct path's basis)?"""
    srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    srv.bind(("10.200.0.1", 0))
    srv.settimeout(8)
    port = srv.getsockname()[1]

    def echo():
        try:
            data, peer = srv.recvfrom(64)
            srv.sendto(data, peer)
        except OSError:
            pass
    th = threading.Thread(target=echo)
    th.start()
    code = (f"import socket;s=socket.socket(2,2);s.settimeout(4);s.sendto(b'lamina',('10.200.0.1',{port}));"
            "print(s.recvfrom(64)[0].decode())")
    r = subprocess.run(["ip", "netns", "exec", a.ns, "python3", "-c", code], capture_output=True, text=True, timeout=15)
    th.join()
    srv.close()
    return "ok" if r.stdout.strip() == "lamina" else f"failed: {r.stderr.strip()[-200:]}"


def echo_server():
    """UDP echo on the runner's 10.200.0.1 for the VM's own test (through QEMU's user network)"""
    srv = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    srv.bind(("10.200.0.1", 0))

    def loop():
        while True:
            try:
                data, peer = srv.recvfrom(64)
                srv.sendto(data, peer)
            except OSError:
                return
    threading.Thread(target=loop, daemon=True).start()
    return srv.getsockname()[1]


UDP_PROBE = udp_probe()
ECHO_PORT = echo_server()
print("udp probe namespace -> runner -> namespace:", UDP_PROBE, flush=True)

xres, yres = a.res.split("x")
for f in ("markers.log", "journal.log", "serial.log"):
    open(P(f), "w").close()
cmd = ["ip", "netns", "exec", a.ns, "qemu-system-x86_64", "-machine", "pc,accel=kvm", "-cpu", "host", "-smp", "2",
       "-m", "2048", "-drive", f"file={a.disk},if=virtio,format={'qcow2' if a.disk.endswith('.qcow2') else 'raw'}", "-snapshot",
       "-netdev", "user,id=n0", "-device", "virtio-net-pci,netdev=n0",
       "-device", "qemu-xhci,id=xhci", "-device", "usb-tablet,bus=xhci.0",
       "-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=64", "-display", "none",
       "-audiodev", "none,id=snd0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd0",
       "-serial", f"file:{P('serial.log')}", "-device", "virtio-serial-pci",
       "-chardev", f"file,id=mk,path={P('markers.log')}", "-device", "virtserialport,chardev=mk,name=lamina.markers",
       "-chardev", f"file,id=jr,path={P('journal.log')}", "-device", "virtserialport,chardev=jr,name=lamina.journal",
       "-chardev", f"socket,id=ctl,path={P('ctl.sock')},server=on,wait=off",
       "-device", "virtserialport,chardev=ctl,name=lamina.ctl",
       "-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(a.override)}",
       "-fw_cfg", f"name=opt/lamina/test-root.sh,file={os.path.abspath(os.path.join(os.path.dirname(__file__), 'e2e_link_root.sh'))}"]
t0 = time.monotonic()
vm = subprocess.Popen(cmd)
timeline, seen = [], 0
log = open(P("e2e-link-run.txt"), "w")


def now():
    return time.monotonic() - t0


def say(text):
    line = f"host+{now():7.1f}s  {text}"
    print(line, flush=True)
    log.write(line + "\n"); log.flush()


def poll():
    """new guest marker lines, each stamped with host time"""
    global seen
    try:
        lines = open(P("markers.log"), encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        return []
    new = lines[seen:]
    seen = len(lines)
    for l in new:
        l = PIN.sub(r"\1 ****", l)
        timeline.append((now(), l))
        say(l)
    return [l for _, l in timeline[len(timeline) - len(new):]]


def wait_for(pattern, timeout, since=None):
    """the first marker (after host time `since`) matching pattern: (host time, line) or None"""
    end = time.monotonic() + timeout
    rx = re.compile(pattern)
    while True:
        poll()
        for t, l in timeline:
            if (since is None or t >= since) and rx.search(l):
                return t, l
        if time.monotonic() > end or vm.poll() is not None:
            return None
        time.sleep(0.2)


def hold(secs):
    end = time.monotonic() + secs
    while time.monotonic() < end and vm.poll() is None:
        poll()
        time.sleep(0.25)


ctl = None


def order(text):
    global ctl
    for _ in range(50):
        try:
            if ctl is None:
                ctl = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                ctl.connect(P("ctl.sock"))
            ctl.sendall((text + "\n").encode())
            return
        except OSError:
            ctl = None
            time.sleep(0.2)
    say(f"could not send {text!r} to the VM")


def snap(tag, timeout=10):
    since = now()
    order(f"snap {tag}")
    r = wait_for(rf"lamina-test: snap {re.escape(tag)} ", timeout, since)
    guest = kv(r[1]) if r else {}
    host = {"host_" + k: v for k, v in netcounters().items()}
    ns = {"ns_" + k: v for k, v in netcounters(a.ns).items()}
    return {**guest, **host, **ns}


def netcounters(ns=None):
    """the IP fragment/reassembly counters of the runner (or of the VM's namespace)"""
    cmdl = (["ip", "netns", "exec", ns] if ns else []) + ["cat", "/proc/net/snmp"]
    rows = [l.split() for l in subprocess.run(cmdl, capture_output=True, text=True).stdout.splitlines()]
    d = {}
    for i in range(0, len(rows) - 1, 2):
        if rows[i] and rows[i][0] == "Ip:":
            for k, v in zip(rows[i][1:], rows[i + 1][1:]):
                if k in ("ReasmReqds", "ReasmOKs", "ReasmFails", "FragOKs", "FragFails", "FragCreates"):
                    d["ip_" + k] = int(v)
    return d


def kv(line):
    d = {}
    for k, v in re.findall(r"(\w+)=(~?[-\d.]+)", line):
        try:
            d[k] = float(v.lstrip("~"))
        except ValueError:
            pass
    return d


def ping(tag, n=50):
    since = now()
    order(f"ping {tag} {n}")
    r = wait_for(rf"lamina-test: ping {re.escape(tag)} ", n * 1.5 + 20, since)
    if not r:
        return {}
    d = kv(r[1])
    m = re.search(r"kind=(\w+)", r[1])
    d["kind"] = m.group(1) if m else "?"
    return d


def capture(secs):
    """UDP on the Lamina's line (veth-h): towards the Lamina, packet sizes and fragments (the
    WireGuard packets carrying the stream); both ways, the busiest flows (who talks to whom)"""
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(0x0003))
    s.bind((a.dev, 0))
    s.settimeout(0.5)
    sizes, frags, n_udp, flows = {}, 0, 0, {}
    end = time.monotonic() + secs
    while time.monotonic() < end:
        try:
            data, addr = s.recvfrom(65535)
        except socket.timeout:
            continue
        if len(data) < 34 or data[12:14] != b"\x08\x00":
            continue
        ip = data[14:]
        if ip[9] != 17:
            continue
        ihl = (ip[0] & 0x0F) * 4
        src, dst = socket.inet_ntoa(ip[12:16]), socket.inet_ntoa(ip[16:20])
        ff = struct.unpack("!H", ip[6:8])[0]
        sp, dp = struct.unpack("!HH", ip[ihl:ihl + 4]) if not (ff & 0x1FFF) and len(ip) >= ihl + 4 else (0, 0)
        way = "to-lamina" if addr[2] == socket.PACKET_OUTGOING else "from-lamina"
        k = f"{way} {src}:{sp} -> {dst}:{dp}"
        flows[k] = flows.get(k, 0) + 1
        if way != "to-lamina":
            continue
        n_udp += 1
        total = struct.unpack("!H", ip[2:4])[0]
        if ff & 0x2000 or ff & 0x1FFF:
            frags += 1
        sizes[total] = sizes.get(total, 0) + 1
    s.close()
    big = sorted(sizes.items(), key=lambda kv_: -kv_[1])[:5]
    top = sorted(flows.items(), key=lambda kv_: -kv_[1])[:12]
    return {"udp_packets": n_udp, "fragments": frags, "largest": max(sizes) if sizes else 0,
            "most_common": [{"ip_bytes": k, "count": c} for k, c in big],
            "flows": [{"flow": k, "packets": c} for k, c in top]}


def stats_between(t_a, t_b):
    return [kv(l) for t, l in timeline if t_a + 2 <= t <= t_b + 2 and "stats stream " in l]


def summarize(rows):
    avg = lambda k: round(sum(r.get(k, 0) for r in rows) / len(rows), 2) if rows else None
    tot = lambda k: sum(r.get(k, 0) for r in rows)
    mx = lambda k: max((r.get(k, 0) for r in rows), default=None)
    return {"windows": len(rows), "fps_avg": avg("fps"), "rx_kbps_avg": avg("rx_kbps"), "rtt_ms_avg": avg("rtt"),
            "rtt_ms_max": mx("rtt"), "loss_pct_max": mx("loss_pct"), "loss_pct_avg": avg("loss_pct"),
            "fec_recovered": tot("fec_recovered"), "frames_lost": tot("frames_lost"), "idr_requests": tot("idr_requests"),
            "gaps": tot("gaps"), "decode_errors": tot("decode_errors"), "udp_drops": tot("udp_drops"),
            "total_est_avg": avg("total_est"), "frames": tot("frames"), "convert_ms_avg": avg("convert"),
            "render_ms_avg": avg("render"), "decode_ms_avg": avg("decode"), "cpu_pct_avg": avg("cpu_pct")}


def delta(b, e):
    return {k: e[k] - b[k] for k in e if k in b and isinstance(e[k], (int, float)) and k != "kind"}


def netem(spec):
    subprocess.run(["tc", "qdisc", "del", "dev", a.dev, "root"], stderr=subprocess.DEVNULL)
    if spec:
        subprocess.run(["tc", "qdisc", "add", "dev", a.dev, "root"] + spec.split(), check=True)


UDP_RULES = [["OUTPUT", "-p", "udp", "!", "--dport", "53", "-j", "DROP"],
             ["INPUT", "-p", "udp", "!", "--sport", "53", "-j", "DROP"]]


def udp(block):
    for r in UDP_RULES:
        subprocess.run(["ip", "netns", "exec", a.ns, "iptables", "-I" if block else "-D", r[0]] + r[1:],
                       check=block, stderr=subprocess.DEVNULL)


def first(pattern, since=None):
    for t, l in timeline:
        if (since is None or t >= since) and re.search(pattern, l):
            return round(t, 2)
    return None


result = {"udp_probe": UDP_PROBE, "connect": {}, "packets": [], "loss": [], "path": {}}
cur_size = None
try:
    ok = wait_for(r"stats stream ", a.wait_stream)
    if not ok:
        raise SystemExit("FAIL: no stream within %d s" % a.wait_stream)
    c = result["connect"]
    c["host_s"] = {"vm_started": 0.0, "link_joining": first(r"link: joining"), "tailscale_running": first(r"lamina-test: tailscale Running"),
                   "pc_node_seen": first(r"lamina-test: path (direct|relay)"), "first_direct": first(r"lamina-test: path direct"),
                   "link_up_mark": first(r"link: up as"), "kiosk_found_pc": first(r"connect: .* via Lamina Link"),
                   "stream_connected": first(r"stream: connection started"),
                   "first_stats": round(ok[0], 2)}
    h = c["host_s"]
    if h["pc_node_seen"] is not None and h["first_direct"] is not None:
        c["direct_after_pc_seen_s"] = round(h["first_direct"] - h["pc_node_seen"], 2)
    m = re.search(r"video packets of (\d+) bytes", " ".join(l for _, l in timeline))
    cur_size = int(m.group(1)) if m else None
    c["first_path"] = next((l.split("lamina-test: path ", 1)[1] for _, l in timeline if "lamina-test: path " in l
                            and "path none" not in l), None)
    # can the VM's own UDP reach the runner's 10.200.0.1 through QEMU's user network? (a LAN-like
    # direct path to lamina-hostlink, whose endpoints include 10.200.0.1:<port>, needs exactly that)
    since = now()
    order(f"udpecho {ECHO_PORT}")
    r = wait_for(r"lamina-test: udpecho ", 15, since)
    result["vm_udp_to_runner"] = r[1].split("lamina-test: ", 1)[1] if r else "no answer from the VM"
    hold(8)

    # ---- packet sizes (no trouble on the line)
    for size in [int(x) for x in a.sizes.split(",")]:
        if size != cur_size:
            since = now()
            order(f"packet {size}")
            r = wait_for(rf"video packets of {size} bytes", 90, since)
            r2 = wait_for(r"stats stream ", 120, r[0] if r else since)
            if not r2:
                say(f"PACKETS {size}: no stream with {size}-byte packets")
                result["packets"].append({"size": size, "stream": False})
                cur_size = size
                continue
            cur_size = size
            # Sunshine keeps sending the previous session's stream for ~10 s after a restart:
            # measure only once it has stopped
            hold(15)
        say(f"PACKETS {size}: measuring {a.hold} s")
        b = snap(f"p{size}a")
        tb = now()
        cap = {}
        th = threading.Thread(target=lambda: cap.update(capture(min(10, a.hold))))
        th.start()
        hold(a.hold)
        th.join()
        e = snap(f"p{size}b")
        d = delta(b, e)
        row = {"size": size, "stream": True, "seconds": round(now() - tb, 1), "counters": d, "wire": cap,
               "stats": summarize(stats_between(tb, now()))}
        if d.get("ts_rx_packets"):
            row["tailscale0_avg_packet_bytes"] = round(d["ts_rx_bytes"] / d["ts_rx_packets"], 1)
        result["packets"].append(row)
        say(f"PACKETS {size}: {json.dumps(row)}")

    # ---- FEC against loss, with our packet size
    if cur_size != 1200:
        since = now()
        order("packet 1200")
        r = wait_for(r"video packets of 1200 bytes", 90, since)
        wait_for(r"stats stream ", 120, r[0] if r else since)
        hold(15)

    # ---- drawing the picture: changed bands only (as shipped) vs whole frames (LAMINA_PARTIAL=0),
    # with every frame changing (the noisy test picture): the conversion's cost per frame
    draw = result["draw"] = {}
    b = snap("draw-a")
    tb = now()
    hold(20)
    e = snap("draw-b")
    draw["changed_bands"] = summarize(stats_between(tb, now()))
    # is the VM's CPU really its own? the host taking it (steal) or a loaded runner would make the
    # conversion look slow; the runner's load average and the VM's stolen share, same 20 s
    d = delta(b, e)
    ticks = d.get("cpu_busy", 0) + d.get("cpu_idle", 0) + d.get("cpu_steal", 0)
    draw["vm_cpu"] = {"busy_pct": round(100 * d.get("cpu_busy", 0) / ticks, 1) if ticks else None,
                      "steal_pct": round(100 * d.get("cpu_steal", 0) / ticks, 1) if ticks else None,
                      "runner_load_1min": os.getloadavg()[0], "runner_cpus": os.cpu_count()}
    since = now()
    order("set LAMINA_PARTIAL 0")
    r = wait_for(r"whole frames\)", 90, since)
    wait_for(r"stats stream ", 120, r[0] if r else since)
    hold(15)
    tb = now()
    hold(20)
    draw["whole_frames"] = summarize(stats_between(tb, now()))
    say(f"DRAW: {json.dumps(draw)}")
    since = now()
    order("set LAMINA_PARTIAL 1")
    r = wait_for(r"changed bands only\)", 90, since)
    wait_for(r"stats stream ", 120, r[0] if r else since)
    hold(15)

    for loss in [float(x) for x in a.losses.split(",")]:
        netem(f"netem loss {loss}%" if loss else None)
        say(f"LOSS {loss}%: {a.hold} s")
        tb = now()
        hold(a.hold)
        netem(None)
        row = {"loss_pct_set": loss, "stats": summarize(stats_between(tb, now()))}
        result["loss"].append(row)
        say(f"LOSS {loss}%: {json.dumps(row)}")
        hold(6)

    # ---- direct, relay only, direct again
    p = result["path"]
    p["direct_ping"] = ping("direct1")
    tb = now()
    hold(15)
    p["direct_stats"] = summarize(stats_between(tb, now()))
    say("PATH: blocking UDP on the Lamina's line (relay only)")
    t_block = now()
    udp(True)
    r = wait_for(r"lamina-test: path relay", 90, t_block)
    p["relay_after_block_s"] = round(r[0] - t_block, 2) if r else None
    rs = wait_for(r"stats stream ", 60, r[0] if r else t_block)
    p["relay_path"] = r[1].split("lamina-test: path ", 1)[1] if r else None
    hold(5)
    tb = now()
    p["relay_ping"] = ping("relay")
    hold(max(0, 20 - (now() - tb)))
    p["relay_stats"] = summarize(stats_between(tb, now()))
    # the stream's own view of the switch: the 5 s windows from blocking until the relay settled
    p["switch_stats"] = summarize(stats_between(t_block, tb))
    say("PATH: UDP allowed again")
    t_open = now()
    udp(False)
    r = wait_for(r"lamina-test: path direct", 180, t_open)
    p["direct_after_unblock_s"] = round(r[0] - t_open, 2) if r else None
    hold(5)
    p["direct_ping_again"] = ping("direct2")
    tb = now()
    hold(15)
    p["direct_again_stats"] = summarize(stats_between(tb, now()))
finally:
    netem(None)
    udp(False)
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

result["path_changes"] = [{"host_s": round(t, 2), "path": l.split("lamina-test: path ", 1)[1]} for t, l in timeline
                          if "lamina-test: path " in l]
json.dump(result, open(P("e2e-link-result.json"), "w"), indent=1)
with open(P("e2e-link-summary.txt"), "w") as f:
    f.write(f"UDP from the Lamina's namespace to the runner and back: {result['udp_probe']}\n")
    f.write(f"UDP from the VM (QEMU user network) to the runner and back: {result.get('vm_udp_to_runner')}\n\n")
    f.write("CONNECT (seconds since the VM started)\n")
    for k, v in result["connect"].get("host_s", {}).items():
        f.write(f"  {k:20} {v}\n")
    f.write(f"  direct after the PC's node was seen: {result['connect'].get('direct_after_pc_seen_s')} s; "
            f"first path: {result['connect'].get('first_path')}\n\n")
    f.write("PACKET SIZE (no trouble)   reasm_reqds reasm_fails  ts0 avg pkt  wire: largest IP pkt, fragments  "
            "fps  rx_kbps  frames_lost  loss%max\n")
    for r in result["packets"]:
        if not r.get("stream"):
            f.write(f"  {r['size']:5}  NO STREAM\n")
            continue
        c, w, s = r["counters"], r["wire"], r["stats"]
        f.write(f"  {r['size']:5}                    {c.get('ip_ReasmReqds', '?'):>8} {c.get('ip_ReasmFails', '?'):>8}"
                f"  {r.get('tailscale0_avg_packet_bytes', '?'):>9}    {w.get('largest')}, {w.get('fragments')} of "
                f"{w.get('udp_packets')}  {s['fps_avg']}  {s['rx_kbps_avg']}  {s['frames_lost']}  {s['loss_pct_max']}\n")
    for r in result["packets"][:1]:
        f.write("  UDP flows on the Lamina's line during the first packet phase (10 s):\n")
        for fl in (r.get("wire") or {}).get("flows", []):
            f.write(f"    {fl['packets']:6}  {fl['flow']}\n")
    f.write("\nDRAWING (every frame changes)     convert ms  render ms  decode ms  fps  lamina-stream CPU %\n")
    for k, s_ in (result.get("draw") or {}).items():
        if k == "vm_cpu":
            f.write(f"  the VM's CPU meanwhile: {s_}\n")
            continue
        f.write(f"  {k:30} {s_.get('convert_ms_avg')}  {s_.get('render_ms_avg')}  {s_.get('decode_ms_avg')}  "
                f"{s_.get('fps_avg')}  {s_.get('cpu_pct_avg')}\n")
    f.write("\nLOSS (1200-byte packets; Sunshine's default FEC 20 %)  loss%avg  fec_recovered  frames_lost  idr  fps\n")
    for r in result["loss"]:
        s = r["stats"]
        f.write(f"  {r['loss_pct_set']:4}%   {s['loss_pct_avg']}  {s['fec_recovered']}  {s['frames_lost']}  "
                f"{s['idr_requests']}  {s['fps_avg']}\n")
    p = result["path"]
    f.write("\nPATH\n")
    for k in ("direct_ping", "relay_ping", "direct_ping_again"):
        q = p.get(k) or {}
        f.write(f"  {k:18} {q.get('kind', '?')}: avg {q.get('avg')} p50 {q.get('p50')} p95 {q.get('p95')} "
                f"max {q.get('max')} ms, lost {q.get('lost')}/{q.get('n')}\n")
    for k in ("direct_stats", "relay_stats", "switch_stats", "direct_again_stats"):
        s = p.get(k) or {}
        f.write(f"  {k:18} stream rtt avg {s.get('rtt_ms_avg')} ms, fps {s.get('fps_avg')}, frames lost "
                f"{s.get('frames_lost')}, idr {s.get('idr_requests')}\n")
    f.write(f"  relay {p.get('relay_path')} took over {p.get('relay_after_block_s')} s after UDP was blocked; "
            f"direct again {p.get('direct_after_unblock_s')} s after it was allowed\n")
    f.write("\npath changes: " + ", ".join(f"+{x['host_s']}s {x['path']}" for x in result["path_changes"]) + "\n")
print(open(P("e2e-link-summary.txt")).read(), flush=True)
sys.exit(0 if result["packets"] else 1)
