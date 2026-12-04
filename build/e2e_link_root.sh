#!/bin/sh
# e2e_link_root.sh: CI only (the Lamina Link end-to-end test). Passed into the test VM through QEMU
# fw_cfg and run as root by lamina-override.service; never part of the image.
#
# Starts a small agent in the VM that
#   - marks every change of the path to the PC on Lamina Link (direct <address> / relay <DERP>),
#     read from tailscaled's local API every 0.25 s
#   - takes orders from the test runner on the virtio port lamina.ctl, one per line:
#       snap TAG        the kernel's IP fragment/reassembly counters and tailscale0's packet counts
#       packet N        restart the stream with N-byte video packets (LAMINA_LINK_PACKET_SIZE)
#       ping TAG N      N round trips to the PC through Lamina Link (ICMP, else a TCP handshake)
# and reports on the markers port as "lamina-test: ...". Numbers only.
# tailscaled tells about every disco ping and pong (why a path is direct or relayed)
grep -q '^TS_DEBUG_DISCO=' /etc/default/tailscaled 2>/dev/null || echo 'TS_DEBUG_DISCO=true' >> /etc/default/tailscaled
cat > /run/lamina/e2e-agent.py <<'EOT'
import json, os, re, socket, struct, subprocess, threading, time

MARKS = "/dev/virtio-ports/lamina.markers"
CTL = "/dev/virtio-ports/lamina.ctl"
OVR = "/run/lamina/override.conf"


def mark(text):
    with open("/proc/uptime") as f:
        up = f.read().split()[0]
    line = f"LAMINA {up} lamina-test: {text}\n".encode()
    for _ in range(40):                       # lamina-stream opens the port for a moment per line
        try:
            fd = os.open(MARKS, os.O_WRONLY | os.O_NONBLOCK)
            try:
                os.write(fd, line)
            finally:
                os.close(fd)
            return
        except OSError:
            time.sleep(0.025)


def localapi(path):
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(2)
    try:
        s.connect("/var/run/tailscale/tailscaled.sock")
        s.sendall(f"GET {path} HTTP/1.0\r\nHost: local-tailscaled.sock\r\n\r\n".encode())
        data = b""
        while True:
            b = s.recv(65536)
            if not b:
                break
            data += b
    finally:
        s.close()
    return json.loads(data.split(b"\r\n\r\n", 1)[1])


def pc_peer(st):
    for p in (st.get("Peer") or {}).values():
        if p.get("HostName", "").startswith("lamina-host") and p.get("TailscaleIPs"):
            return p
    return None


def pathwatch():
    last_state, last_path, last_eps, last_dump = None, None, None, 0.0
    while True:
        try:
            st = localapi("/localapi/v0/status")
            state = st.get("BackendState", "")
            p = pc_peer(st)
            if p is None:
                path = "none"
            elif p.get("CurAddr"):
                path = "direct " + p["CurAddr"]
            else:
                path = "relay " + (p.get("Relay") or "?")
            if state != last_state:
                mark(f"tailscale {state}")
                last_state = state
            if path != last_path:
                mark(f"path {path}")
                last_path = path
            # where each side can be reached (to see why a path is direct or relayed)
            eps = " ".join(sorted((p or {}).get("Addrs") or [])) if p else ""
            if p and (eps != last_eps or (path.startswith("relay") and time.monotonic() - last_dump > 30)):
                me = " ".join(sorted((st.get("Self") or {}).get("Addrs") or []))
                mark(f"endpoints PC=[{eps}] self=[{me}]")
                last_eps, last_dump = eps, time.monotonic()
        except Exception as e:  # noqa: BLE001
            if last_state != "error":
                mark(f"tailscale status: {type(e).__name__}")
                last_state = "error"
        time.sleep(0.25)


def counters():
    d = {}
    with open("/proc/net/snmp") as f:
        rows = [l.split() for l in f]
    for i in range(0, len(rows) - 1, 2):
        if rows[i][0] in ("Ip:", "Udp:"):
            for k, v in zip(rows[i][1:], rows[i + 1][1:]):
                d[rows[i][0][:-1].lower() + "_" + k] = int(v)
    keep = {k: d.get(k, 0) for k in ("ip_ReasmReqds", "ip_ReasmOKs", "ip_ReasmFails", "ip_FragOKs", "ip_FragFails",
                                     "ip_FragCreates", "udp_InDatagrams", "udp_InErrors", "udp_RcvbufErrors")}
    with open("/proc/stat") as f:          # CPU time the host took from this VM (steal), in ticks
        cpu = f.readline().split()
    keep.update(cpu_busy=sum(int(x) for x in cpu[1:4]) + int(cpu[6]) + int(cpu[7]), cpu_idle=int(cpu[4]),
                cpu_steal=int(cpu[8]) if len(cpu) > 8 else 0)
    with open("/proc/net/dev") as f:
        for l in f:
            if l.strip().startswith("tailscale0:"):
                v = l.split(":", 1)[1].split()
                keep.update(ts_rx_bytes=int(v[0]), ts_rx_packets=int(v[1]), ts_rx_drop=int(v[3]),
                            ts_tx_bytes=int(v[8]), ts_tx_packets=int(v[9]))
    return keep


def pc_address():
    try:
        return open("/run/lamina/link-host").read().strip()
    except OSError:
        return ""


def icmp_rtt(addr, ident, seq, timeout=1.0):
    s = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_ICMP)
    s.settimeout(timeout)
    try:
        hdr = struct.pack("!BBHHH", 8, 0, 0, ident, seq)
        payload = b"lamina" * 8
        csum = 0
        msg = hdr + payload
        for i in range(0, len(msg), 2):
            csum += (msg[i] << 8) + (msg[i + 1] if i + 1 < len(msg) else 0)
        csum = (csum >> 16) + (csum & 0xFFFF)
        csum = ~(csum + (csum >> 16)) & 0xFFFF
        msg = struct.pack("!BBHHH", 8, 0, csum, ident, seq) + payload
        t0 = time.monotonic()
        s.sendto(msg, (addr, 0))
        while True:
            data, src = s.recvfrom(2048)
            ihl = (data[0] & 0x0F) * 4
            typ, _, _, rid, rseq = struct.unpack("!BBHHH", data[ihl:ihl + 8])
            if typ == 0 and rid == ident and rseq == seq and src[0] == addr:
                return (time.monotonic() - t0) * 1000
            if time.monotonic() - t0 > timeout:
                return None
    except OSError:
        return None
    finally:
        s.close()


def tcp_rtt(addr, port=47989, timeout=1.0):
    t0 = time.monotonic()
    try:
        c = socket.create_connection((addr, port), timeout=timeout)
        ms = (time.monotonic() - t0) * 1000
        c.close()
        return ms
    except OSError:
        return None


def ping(tag, n):
    addr = pc_address()
    if not addr:
        mark(f"ping {tag} no PC address")
        return
    kind = "icmp" if any(icmp_rtt(addr, 0x4C4D, i) is not None for i in range(3)) else "tcp"
    got, lost = [], 0
    for i in range(n):
        ms = icmp_rtt(addr, 0x4C4D, 100 + i) if kind == "icmp" else tcp_rtt(addr)
        if ms is None:
            lost += 1
        else:
            got.append(ms)
        time.sleep(0.2)
    if not got:
        mark(f"ping {tag} kind={kind} n={n} lost={lost}")
        return
    got.sort()
    p95 = got[min(len(got) - 1, int(len(got) * 0.95))]
    mark(f"ping {tag} kind={kind} n={n} lost={lost} min={got[0]:.2f} avg={sum(got) / len(got):.2f} "
         f"p50={got[len(got) // 2]:.2f} p95={p95:.2f} max={got[-1]:.2f}")


def setting(key, value, why):
    """change one stream setting in the test's overrides and restart the stream with it"""
    try:
        lines = [l for l in open(OVR).read().splitlines() if not l.startswith(key + "=")]
    except OSError:
        lines = []
    lines.append(f"{key}={value}")
    with open(OVR + ".tmp", "w") as f:
        f.write("\n".join(lines) + "\n")
    os.chmod(OVR + ".tmp", 0o644)
    os.replace(OVR + ".tmp", OVR)
    mark(f"{why}: restarting the stream")
    subprocess.run(["systemctl", "restart", "lamina-kiosk.service"], check=False)


def packet(n):
    setting("LAMINA_LINK_PACKET_SIZE", int(n), f"packet size {int(n)}")


def udpecho(port):
    """one UDP packet from the VM to the runner's 10.200.0.1:port and back (through QEMU's user network)"""
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3)
    try:
        s.sendto(b"lamina", ("10.200.0.1", int(port)))
        data, src = s.recvfrom(64)
        mark(f"udpecho {port} ok from {src[0]}:{src[1]}")
    except OSError as e:
        mark(f"udpecho {port} failed: {type(e).__name__}")
    finally:
        s.close()


def control():
    while True:
        try:
            with open(CTL, "rb", buffering=0) as f:
                buf = b""
                while True:
                    b = f.read(256)
                    if not b:
                        break                       # the runner is not connected (yet)
                    buf += b
                    while b"\n" in buf:
                        line, buf = buf.split(b"\n", 1)
                        w = line.decode(errors="replace").split()
                        if not w:
                            continue
                        if w[0] == "snap" and len(w) == 2:
                            mark(f"snap {w[1]} " + " ".join(f"{k}={v}" for k, v in counters().items()))
                        elif w[0] == "packet" and len(w) == 2 and w[1].isdigit():
                            packet(w[1])
                        elif w[0] == "udpecho" and len(w) == 2 and w[1].isdigit():
                            threading.Thread(target=udpecho, args=(w[1],), daemon=True).start()
                        elif w[0] == "set" and len(w) == 3 and w[1] in ("LAMINA_PARTIAL",) and w[2].isdigit():
                            setting(w[1], w[2], f"{w[1]}={w[2]}")
                        elif w[0] == "ping" and len(w) == 3 and w[2].isdigit():
                            threading.Thread(target=ping, args=(w[1], int(w[2])), daemon=True).start()
                        else:
                            mark("unknown order: " + " ".join(w)[:60])
        except OSError:
            pass
        time.sleep(0.3)


threading.Thread(target=pathwatch, daemon=True).start()
mark("agent up")
control()
EOT
systemd-run --no-block --collect --unit=lamina-test-e2e -p DefaultDependencies=no python3 -I /run/lamina/e2e-agent.py ||
  (setsid python3 -I /run/lamina/e2e-agent.py > /dev/null 2>&1 &)
