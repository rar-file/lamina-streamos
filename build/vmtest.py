#!/usr/bin/env python3
"""vmtest.py: boot the built disk in QEMU (KVM if available), watch the guest's timing marks and
take screenshots over QMP. Disk is opened with -snapshot, so the image is never changed.

usage: vmtest.py DISK OUTDIR [--seconds 150] [--override FILE] [--res 1920x1080] [--tag NAME]

  --override FILE   pass FILE as fw_cfg opt/lamina/stream.conf (the guest's test hook)
Writes OUTDIR/<tag>-*.png, OUTDIR/<tag>-markers.log, -journal.log, -serial.log, -timeline.txt
"""
import argparse, json, os, socket, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument("disk"); ap.add_argument("out")
ap.add_argument("--seconds", type=int, default=150)
ap.add_argument("--override"); ap.add_argument("--res", default="1920x1080")
ap.add_argument("--tag", default="boot")
a = ap.parse_args()
os.makedirs(a.out, exist_ok=True)
P = lambda n: os.path.abspath(os.path.join(a.out, f"{a.tag}-{n}"))
qmp_path = P("qmp.sock")
for f in (qmp_path,):
    if os.path.exists(f): os.remove(f)
xres, yres = a.res.split("x")
kvm = os.access("/dev/kvm", os.R_OK | os.W_OK)
cmd = ["qemu-system-x86_64", "-machine", "pc" + (",accel=kvm" if kvm else ""),
       "-cpu", "host" if kvm else "max", "-smp", "2", "-m", "2048",
       "-drive", f"file={a.disk},if=virtio,format=qcow2", "-snapshot",
       "-netdev", "user,id=n0", "-device", "e1000,netdev=n0",
       "-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=32",
       "-device", "qemu-xhci", "-device", "usb-tablet",
       "-display", "none", "-qmp", f"unix:{qmp_path},server=on,wait=off",
       "-serial", f"file:{P('serial.log')}",
       "-device", "virtio-serial-pci",
       "-chardev", f"file,id=mk,path={P('markers.log')}",
       "-device", "virtserialport,chardev=mk,name=lamina.markers",
       "-chardev", f"file,id=jr,path={P('journal.log')}",
       "-device", "virtserialport,chardev=jr,name=lamina.journal"]
if a.override:
    cmd += ["-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(a.override)}"]
print(" ".join(cmd), flush=True)
t0 = time.monotonic()
vm = subprocess.Popen(cmd)

def qmp():
    for _ in range(100):
        try:
            s = socket.socket(socket.AF_UNIX); s.connect(qmp_path); break
        except OSError:
            time.sleep(0.1)
    f = s.makefile("rw")
    f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
    return f

q = qmp()
def shot(name):
    path = P(name + ".png")
    q.write(json.dumps({"execute": "screendump", "arguments": {"filename": path, "format": "png"}}) + "\n"); q.flush()
    while True:
        r = json.loads(q.readline())
        if "return" in r or "error" in r:
            break
    print(f"[{time.monotonic()-t0:6.1f}s] screenshot {path} {r.get('error','')}", flush=True)

timeline, seen, n_shot, last_periodic = [], 0, 0, 0
want = [("splash shown", "connecting"), ("pin ", "pin"), ("paired", "paired"), ("streaming", "streaming")]
taken = set()
end = t0 + a.seconds
while time.monotonic() < end and vm.poll() is None:
    time.sleep(0.25)
    now = time.monotonic() - t0
    try:
        lines = open(P("markers.log"), encoding="utf-8", errors="replace").read().splitlines()
    except OSError:
        lines = []
    for line in lines[seen:]:
        timeline.append(f"host+{now:6.1f}s  {line}")
        print(timeline[-1], flush=True)
        for key, name in want:
            if key in line and name not in taken:
                taken.add(name)
                time.sleep(2.0 if name != "streaming" else 6.0)   # let the frame settle
                shot(name)
    seen = len(lines)
    if now - last_periodic >= 20:
        last_periodic = now; n_shot += 1; shot(f"t{int(now):03d}")
shot("final")
q.write(json.dumps({"execute": "quit"}) + "\n"); q.flush()
vm.wait(timeout=30)
open(P("timeline.txt"), "w").write("\n".join(timeline) + "\n")

# Fail if the screen never showed our splash: a (nearly) one-colour frame means nothing drew.
from PIL import Image
img = Image.open(P("final.png")).convert("RGB")
colours = img.getcolors(maxcolors=1 << 22) or []
top = max(colours)[0] / (img.width * img.height) if colours else 1.0
graphite = sum(c for c, rgb in colours if rgb == (0x2C, 0x2D, 0x30)) / (img.width * img.height)
print(f"final frame: {len(colours)} colours, dominant {top:.1%}, graphite {graphite:.1%}", flush=True)
if len(colours) < 3 or top > 0.999:
    print("FAIL: the final screen is blank (one colour)", flush=True)
    sys.exit(1)
print("done", flush=True)
