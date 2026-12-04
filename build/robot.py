#!/usr/bin/env python3
"""robot.py: the robot Lamina. A StreamOS VM on a GitHub runner joins the PRODUCTION Lamina Link with
the ephemeral CI key and streams one cloud PC (lamina-host-cloud*) for a few minutes, running the
cloud PC's "Lamina robot" app (a moving test picture at the size and rate asked for). It carries the
robot identity (paired with the cloud PC once, by cloudpc/robot_pair.py), so it never pairs.

Never used on the owner's PC: only lamina-host-cloud* nodes may be streamed (checked here).
Numbers only (no screenshots): fps, the PC's time from capture to sent (host), round trip, loss,
click-to-photon estimate (total), and the path (direct or relayed).

usage: sudo -E robot.py DISK OUTDIR --node lamina-host-cloud [--seconds 180] [--res 1920x1080] [--fps 60]
env: LAMINA_LINK_CI_KEY (the CI's Lamina Link key), LAMINA_ROBOT_IDENTITY (base64 tar.gz: client.pem, key.pem)
"""
import argparse, json, os, re, statistics, sys, tempfile, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from featvm import VM  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--node", required=True)
ap.add_argument("--seconds", type=int, default=180)
ap.add_argument("--res", default="1920x1080")
ap.add_argument("--fps", type=int, default=60)
ap.add_argument("--bitrate", type=int, default=10000)
a = ap.parse_args()
if not a.node.startswith("lamina-host-cloud"):
    sys.exit("robot.py streams cloud PCs only (lamina-host-cloud*)")
key, ident = os.environ.get("LAMINA_LINK_CI_KEY", ""), os.environ.get("LAMINA_ROBOT_IDENTITY", "")
if not key or not ident:
    sys.exit("LAMINA_LINK_CI_KEY and LAMINA_ROBOT_IDENTITY are needed")
os.makedirs(a.out, exist_ok=True)
priv = tempfile.mkdtemp(prefix="robot-")            # the key and the identity: never in OUTDIR
os.chmod(priv, 0o700)
override = os.path.join(priv, "override.conf")
with open(override, "w") as f:
    f.write("\n".join([
        "LAMINA_LINK=on", f"LAMINA_LINK_KEY={key}", f"LAMINA_LINK_PC={a.node}", "LAMINA_HOST=192.0.2.1",
        'LAMINA_APP="Lamina robot"', f"LAMINA_RES={a.res}", f"LAMINA_SCREEN={a.res}", f"LAMINA_FPS={a.fps}",
        f"LAMINA_BITRATE={a.bitrate}", "LAMINA_STATS_REPORT=off", "LAMINA_WIFI=off", ""]))
root = os.path.join(priv, "root.sh")
with open(root, "w") as f:
    f.write("#!/bin/sh\n# the robot identity (paired with the cloud PC), before lamina-stream needs it\n"
            "mkdir -p /var/lib/lamina/client\n"
            f"echo '{ident}' | base64 -d | tar -xz -C /var/lib/lamina/client\n"
            "chown -R lamina:lamina /var/lib/lamina/client; chmod 700 /var/lib/lamina/client; "
            "chmod 600 /var/lib/lamina/client/key.pem\n")
tag = a.node
vm = VM(a.disk, a.out, tag, override, root, res=a.res, mem=2048, smp=2)
res = {"node": a.node, "res": a.res, "fps_asked": a.fps, "seconds": a.seconds, "bad": []}


def markers():
    try:
        return open(vm.p("markers.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def wait_for(text, timeout):
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        m = markers()
        if text in m:
            return True
        if re.search(r"\bpin \d{4}\b|Pairing with", m):
            res["bad"].append("the cloud PC asked for a PIN: the robot identity is not paired")
            return False
        time.sleep(0.5)
    return False


try:
    t0 = time.monotonic()
    if not wait_for("streaming", 360):
        res["bad"].append("never streamed")
        raise RuntimeError
    res["to_stream_s"] = round(time.monotonic() - t0, 1)
    vm.log("streaming; measuring")
    n0 = markers().count("stats stream")
    time.sleep(a.seconds)
    m = markers()
    lines = [l for l in m.splitlines() if "stats stream" in l][n0:]
    num = lambda k: [float(x.group(1)) for l in lines for x in [re.search(rf"\b{k}=~?([0-9.]+)", l)] if x]
    def summ(k):
        v = sorted(num(k))
        if not v:
            return None
        return {"median": round(statistics.median(v), 1), "p95": round(v[min(len(v) - 1, int(len(v) * 0.95))], 1),
                "min": round(v[0], 1), "max": round(v[-1], 1)}
    res["reports"] = len(lines)
    for k, name in [("fps", "fps"), ("host", "pc_capture_to_sent_ms"), ("rtt", "rtt_ms"), ("xfer", "transfer_ms"),
                    ("decode", "decode_ms"), ("total_est", "click_to_photon_ms"), ("loss_pct", "loss_pct"),
                    ("rx_kbps", "rx_kbps"), ("bitrate", "bitrate_kbps"), ("jitter_p95", "jitter_p95_ms")]:
        res[name] = summ(k)
    res["reconnects"] = m.count("status: Reconnecting")
    res["path"] = [l.split("link: ", 1)[-1] for l in m.splitlines() if "PC node" in l][-2:]
    res["connect"] = [l.split("connect: ", 1)[-1] for l in m.splitlines() if " connect: " in l][-1:]
except Exception:  # noqa: BLE001
    pass
finally:
    vm.stop()
    for p in (override, root):
        os.remove(p)
    os.rmdir(priv)
ok = not res["bad"] and (res.get("fps") or {}).get("median", 0) > 0
res["ok"] = ok
json.dump(res, open(os.path.join(a.out, f"{tag}-results.json"), "w"), indent=1)
print(json.dumps(res, indent=1))
sys.exit(0 if ok else 1)
