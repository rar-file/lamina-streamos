#!/usr/bin/env python3
"""camsend.py SECONDS [PORT]: plays "a Lamina" for the Lamina Cam CI check: sends JPEG camera
frames (640x360, a bar moving across colour stripes) in lamina-calls' CAM format to lamina-cam.exe
on 127.0.0.1:PORT at 30 frames a second, and says HELLO once a second (prints whether the PC
asks for the camera)."""
import io, socket, struct, sys, time
from PIL import Image, ImageDraw

secs = float(sys.argv[1])
port = int(sys.argv[2]) if len(sys.argv) > 2 else 47910
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setblocking(False)
to = ("127.0.0.1", port)
fno, t0, last_hello, wanted = 0, time.monotonic(), 0.0, None
while time.monotonic() - t0 < secs:
    now = time.monotonic()
    if now - last_hello >= 1:
        last_hello = now
        s.sendto(b"LMC1" + bytes([1, 0, 0, 0]) + struct.pack(">I", int(now)), to)
    try:
        while True:
            d = s.recv(64)
            if d[:5] == b"LMC1\x02":
                w = bool(d[6])
                if w != wanted:
                    print(f"{now - t0:5.1f}s the PC {'asks for' if w else 'does not need'} the camera", flush=True)
                    wanted = w
    except BlockingIOError:
        pass
    im = Image.new("RGB", (640, 360))
    dr = ImageDraw.Draw(im)
    for i in range(8):
        dr.rectangle([i * 80, 0, i * 80 + 79, 359], fill=((i * 37) % 256, (i * 91) % 256, (i * 53 + 80) % 256))
    x = (fno * 8) % 640
    dr.rectangle([x, 120, x + 40, 240], fill=(255, 255, 255))
    b = io.BytesIO()
    im.save(b, "JPEG", quality=70)
    jpg = b.getvalue()
    chunks = [jpg[i:i + 1200] for i in range(0, len(jpg), 1200)]
    cap = int(now * 1e6)
    for ci, c in enumerate(chunks):
        hdr = b"LMC1" + bytes([4, 1, 1, 0]) + struct.pack(">IHHQHH", fno, ci, len(chunks), cap, 640, 360)
        s.sendto(hdr + c, to)
    fno += 1
    time.sleep(max(0, t0 + fno / 30 - time.monotonic()))
print(f"sent {fno} frames in {time.monotonic() - t0:.1f} s", flush=True)
