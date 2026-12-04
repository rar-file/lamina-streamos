#!/usr/bin/env python3
"""e2e_link_idle.py SECONDS TAG OUT NAME...: CI only. What the PC-side processes cost while nobody
streams: CPU (ms per minute and % of one core), resident memory, threads, bytes written to disk,
over SECONDS, for every running process whose name is one of NAME (Linux /proc). Numbers only."""
import json, os, sys, time

secs, tag, out, names = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4:]
hz = os.sysconf("SC_CLK_TCK")


def snap():
    d = {}
    for pid in filter(str.isdigit, os.listdir("/proc")):
        try:
            comm = open(f"/proc/{pid}/comm").read().strip()
            if comm not in names:
                continue
            st = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
            status = dict(l.split(":", 1) for l in open(f"/proc/{pid}/status") if ":" in l)
            try:
                io = dict(l.split(": ") for l in open(f"/proc/{pid}/io").read().splitlines())
            except OSError:
                io = {}
            d[pid] = {"name": comm, "cpu_ticks": int(st[11]) + int(st[12]),
                      "rss_kb": int(status.get("VmRSS", "0 kB").split()[0]), "threads": int(status.get("Threads", "0")),
                      "write_bytes": int(io.get("write_bytes", 0))}
        except (OSError, ValueError, IndexError):
            pass
    return d


a, t0 = snap(), time.monotonic()
time.sleep(secs)
b, dt = snap(), time.monotonic() - t0
rows = []
for pid, y in b.items():
    x = a.get(pid)
    if not x:
        continue
    ms = (y["cpu_ticks"] - x["cpu_ticks"]) * 1000 / hz
    rows.append({"process": y["name"], "cpu_ms_per_min": round(ms / dt * 60, 1), "cpu_pct_one_core": round(ms / dt / 10, 3),
                 "rss_mb": round(y["rss_kb"] / 1024, 1), "threads": y["threads"],
                 "kb_written_per_min": round((y["write_bytes"] - x["write_bytes"]) / 1024 / dt * 60, 1)})
lines = [f"IDLE {tag} ({dt:.0f} s, nobody streaming)"] + [
    f"  {r['process']:16} cpu {r['cpu_ms_per_min']:8} ms/min ({r['cpu_pct_one_core']}% of a core)  rss {r['rss_mb']} MB  "
    f"threads {r['threads']}  written {r['kb_written_per_min']} KB/min" for r in rows]
print("\n".join(lines), flush=True)
os.makedirs(out, exist_ok=True)
with open(os.path.join(out, "idle.txt"), "a") as f:
    f.write("\n".join(lines) + "\n")
json.dump(rows, open(os.path.join(out, f"idle-{tag}.json"), "w"), indent=1)
