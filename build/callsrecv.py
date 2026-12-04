#!/usr/bin/env python3
"""callsrecv.py: the PC's side of lamina-calls, for CI (test 10). Listens on UDP PORT, answers
each HELLO with WANT mic=1 cam=1, decodes the Opus packets (libopus via ctypes) and the camera's
JPEG frames (Pillow), and reports NUMBERS only (no picture is kept):
camera: frames complete / incomplete, frames per second, size, light level and how much the
picture changes from frame to frame; mic:
packets, lost, reordered, arrival jitter, the tone's frequency, and for each click the test played
in the VM, the delay from "played" to "captured" (both on the VM's clock: the click times come from
the VM's markers, the capture times from the packets).

usage: callsrecv.py PORT SECONDS OUT.json [MARKERS_LOG]
"""
import ctypes, ctypes.util, io, json, math, socket, struct, sys, time
from PIL import Image, ImageStat

port, seconds, out = int(sys.argv[1]), float(sys.argv[2]), sys.argv[3]
markers = sys.argv[4] if len(sys.argv) > 4 else None
lib = ctypes.CDLL(ctypes.util.find_library("opus") or "libopus.so.0")
lib.opus_decoder_create.restype = ctypes.c_void_p
lib.opus_decoder_create.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.POINTER(ctypes.c_int)]
lib.opus_decode.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int, ctypes.POINTER(ctypes.c_int16), ctypes.c_int, ctypes.c_int]
err = ctypes.c_int()
dec = lib.opus_decoder_create(48000, 1, ctypes.byref(err))
assert dec and err.value == 0, "opus decoder"

s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("0.0.0.0", port))
s.settimeout(0.5)
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8 << 20)   # a camera frame arrives as one burst
pcm = ctypes.c_int16 * 5760
t_end = time.monotonic() + seconds
hellos, pkts, seqs, arrivals, frames = 0, 0, [], [], []   # frames: (capture_us, samples)
cam_parts, cam_done, cam_stats = {}, set(), []          # frame -> {chunk: bytes}; finished frames
first = None
while time.monotonic() < t_end:
    try:
        d, addr = s.recvfrom(2048)
    except socket.timeout:
        continue
    if len(d) < 8 or d[:4] != b"LMC1":
        continue
    if d[4] == 1:                                   # HELLO -> WANT mic
        hellos += 1
        s.sendto(b"LMC1" + bytes([2, 1, 1, 0]), addr)
    elif d[4] == 4 and len(d) > 28:                  # a camera chunk
        fno, ci, cc, cap, w, h = struct.unpack(">IHHQHH", d[8:28])
        if fno in cam_done:
            continue
        parts = cam_parts.setdefault(fno, {})
        parts[ci] = d[28:]
        if len(parts) == cc:
            data = b"".join(parts[i] for i in range(cc))
            del cam_parts[fno]
            cam_done.add(fno)
            row = {"frame": fno, "t": time.monotonic(), "cap": cap, "bytes": len(data), "codec": d[5]}
            if d[5] == 1:
                try:
                    im = Image.open(io.BytesIO(data)).convert("L")
                    row["size"] = f"{im.width}x{im.height}"
                    small = im.resize((32, 18))
                    row["mean"] = round(ImageStat.Stat(im).mean[0], 1)
                    row["thumb"] = list(small.getdata())     # 32x18 numbers, only to compare frames
                except Exception as e:
                    row["error"] = str(e)[:80]
            cam_stats.append(row)
    elif d[4] == 3 and len(d) > 20:
        seq, cap = struct.unpack(">IQ", d[8:20])
        buf = pcm()
        n = lib.opus_decode(dec, d[20:], len(d) - 20, buf, 5760, 0)
        if n > 0:
            frames.append((cap, list(buf[:n])))
        pkts += 1
        seqs.append(seq)
        arrivals.append(time.monotonic())
        if first is None:
            first = time.monotonic()
            print(f"first mic packet from {addr[0]}", flush=True)

res = {"hellos": hellos, "packets": pkts}
if pkts:
    span = max(seqs) - min(seqs) + 1
    res["lost"] = span - len(set(seqs))
    res["reordered"] = sum(1 for a, b in zip(seqs, seqs[1:]) if b < a)
    gaps = [(b - a) * 1000 for a, b in zip(arrivals, arrivals[1:])]
    if gaps:
        mean = sum(gaps) / len(gaps)
        res["arrival_ms_mean"] = round(mean, 2)
        res["arrival_jitter_ms"] = round(math.sqrt(sum((g - mean) ** 2 for g in gaps) / len(gaps)), 2)
    frames.sort()
    samples = [x for _, f in frames for x in f]
    # the tone: zero crossings over the quiet-free middle part
    mid = samples[len(samples) // 4: 3 * len(samples) // 4]
    zc = sum(1 for a, b in zip(mid, mid[1:]) if (a < 0) != (b < 0))
    res["tone_hz"] = round(zc / 2 / (len(mid) / 48000), 1) if mid else 0
    res["level_rms"] = round(math.sqrt(sum(x * x for x in mid) / len(mid)), 1) if mid else 0
    # clicks: the VM's markers say when each click was played ("mic test: click N at T");
    # find each in the decoded audio (a jump well above the tone) and compare capture times
    if markers:
        plays = []
        for line in open(markers, errors="replace"):
            if "mic test: click" in line and " at " in line:
                plays.append(float(line.rsplit(" at ", 1)[1].split()[0]))
        delays = []
        for t_play in plays:
            for cap, f in frames:
                t0 = cap / 1e6
                if t0 + len(f) / 48000 < t_play:
                    continue
                hit = next((i for i, x in enumerate(f) if abs(x) > 18000), None)
                if hit is not None:
                    delays.append(round((t0 + hit / 48000 - t_play) * 1000, 1))
                    break
                if t0 > t_play + 1.0:
                    break
        res["clicks_played"] = len(plays)
        res["click_delay_ms"] = delays
if cam_stats:
    ok = [r for r in cam_stats if "mean" in r]
    span = cam_stats[-1]["t"] - cam_stats[0]["t"]
    nums = sorted(r["frame"] for r in cam_stats)
    diffs = []
    for a, b in zip(ok, ok[1:]):
        diffs.append(sum(abs(x - y) for x, y in zip(a["thumb"], b["thumb"])) / len(a["thumb"]))
    caps = [r["cap"] for r in cam_stats]
    gaps = [(b - a) / 1000 for a, b in zip(caps, caps[1:]) if b > a]
    res["cam"] = {
        "frames": len(cam_stats), "decoded": len(ok), "incomplete": len(cam_parts),
        "missing": (nums[-1] - nums[0] + 1) - len(nums), "fps": round((len(cam_stats) - 1) / span, 1) if span > 0 else 0,
        "size": ok[0]["size"] if ok else "", "kbit_s": round(sum(r["bytes"] for r in cam_stats) * 8 / span / 1000) if span > 0 else 0,
        "mean_level": round(sum(r["mean"] for r in ok) / len(ok), 1) if ok else 0,
        "changes_per_frame": round(sum(diffs) / len(diffs), 2) if diffs else 0,
        "capture_gap_ms_median": sorted(gaps)[len(gaps) // 2] if gaps else 0,
        "errors": sorted({r["error"] for r in cam_stats if "error" in r})[:3],
    }
json.dump(res, open(out, "w"), indent=1)
print(json.dumps(res), flush=True)
