"""featvm.py: a StreamOS test VM for the feature tests (QEMU + KVM): QMP (screenshots, keys, link up and
down, suspend/wake), the guest's markers, and a control port into the VM ("lamina.ctl", read by the
test root script: lid close/open, battery level). Screenshots show StreamOS and the CI's own virtual
screens only."""
import json, os, socket, subprocess, time


class VM:
    def __init__(self, disk, out, tag, override, root_script, res="1280x720", nics=None, smp=2, mem=2048, extra=()):
        self.out, self.tag = out, tag
        os.makedirs(out, exist_ok=True)
        for s in ("qmp.sock", "ctl.sock"):
            if os.path.exists(self.p(s)):
                os.remove(self.p(s))
        xres, yres = res.split("x")
        fmt = "raw" if disk.endswith((".img", ".raw")) else "qcow2"
        nics = [("n0", "user", "e1000", "52:54:00:57:00:01")] if nics is None else nics
        cmd = ["qemu-system-x86_64", "-machine", "pc,accel=kvm", "-cpu", "host", "-smp", str(smp), "-m", str(mem),
               "-global", "PIIX4_PM.disable_s3=0",
               "-device", "qemu-xhci,id=xhci", "-device", "usb-tablet,bus=xhci.0",
               "-drive", f"file={disk},if=virtio,format={fmt}", "-snapshot"]
        for nid, backend, model, mac in nics:
            cmd += ["-netdev", f"{backend},id={nid}", "-device", f"{model},netdev={nid},mac={mac}"]
        if not nics:
            cmd += ["-nic", "none"]                      # a laptop with only Wi-Fi
        cmd += ["-vga", "none", "-device", f"VGA,xres={xres},yres={yres},vgamem_mb=64",
                "-audiodev", "none,id=snd0", "-device", "intel-hda", "-device", "hda-output,audiodev=snd0",
                "-display", "none", "-qmp", f"unix:{self.p('qmp.sock')},server=on,wait=off",
                "-serial", f"file:{self.p('serial.log')}",
                "-device", "virtio-serial-pci",
                "-chardev", f"file,id=mk,path={self.p('markers.log')}", "-device", "virtserialport,chardev=mk,name=lamina.markers",
                "-chardev", f"file,id=jr,path={self.p('journal.log')}", "-device", "virtserialport,chardev=jr,name=lamina.journal",
                "-chardev", f"socket,id=ctl,path={self.p('ctl.sock')},server=on,wait=off",
                "-device", "virtserialport,chardev=ctl,name=lamina.ctl",
                "-fw_cfg", f"name=opt/lamina/stream.conf,file={os.path.abspath(override)}",
                "-fw_cfg", f"name=opt/lamina/test-root.sh,file={os.path.abspath(root_script)}", *extra]
        print(" ".join(cmd), flush=True)
        self.t0 = time.monotonic()
        self.proc = subprocess.Popen(cmd)
        self.q = self._connect(self.p("qmp.sock")).makefile("rw")
        self.q.readline(); self.q.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); self.q.flush(); self.q.readline()
        self.ctl = self._connect(self.p("ctl.sock"))
        self.events = []

    def p(self, n):
        return os.path.abspath(os.path.join(self.out, f"{self.tag}-{n}"))

    def T(self):
        return time.monotonic() - self.t0

    def log(self, m):
        print(f"[{self.tag} {self.T():7.1f}s] {m}", flush=True)

    @staticmethod
    def _connect(path):
        for _ in range(100):
            try:
                s = socket.socket(socket.AF_UNIX); s.connect(path); return s
            except OSError:
                time.sleep(0.1)
        raise SystemExit(f"cannot connect {path}")

    def qmp(self, execute, **args):
        self.q.write(json.dumps({"execute": execute, "arguments": args} if args else {"execute": execute}) + "\n"); self.q.flush()
        while True:
            r = json.loads(self.q.readline())
            if "event" in r:
                self.events.append((self.T(), r["event"]))
                continue
            if "return" in r or "error" in r:
                return r

    def send(self, line):
        self.ctl.sendall(line.encode() + b"\n")
        self.log(f"ctl: {line}")

    def key(self, *qcodes):
        self.qmp("send-key", keys=[{"type": "qcode", "data": k} for k in qcodes], **{"hold-time": 80})
        self.log(f"key {'+'.join(qcodes)}")

    def link(self, nid, up):
        r = self.qmp("set_link", name=nid, up=up)
        self.log(f"link {nid} {'up' if up else 'down'} {r.get('error', '')}")

    def shot(self, name):
        r = self.qmp("screendump", filename=self.p(name + ".png"), format="png")
        self.log(f"screenshot {name} {r.get('error', '')}")

    def markers(self):
        try:
            return open(self.p("markers.log"), encoding="utf-8", errors="replace").read()
        except OSError:
            return ""

    def count(self, text):
        return self.markers().count(text)

    def wait(self, text, after=0, timeout=60.0, poll=0.02):
        """time.monotonic() when TEXT has appeared more than AFTER times, else None"""
        t = time.monotonic()
        while time.monotonic() - t < timeout:
            if self.markers().count(text) > after:
                return time.monotonic()
            if self.proc.poll() is not None:
                return None
            time.sleep(poll)
        self.log(f"marker {text!r} not seen in {timeout:.0f} s")
        return None

    def last(self, text):
        lines = [l for l in self.markers().splitlines() if text in l]
        return lines[-1] if lines else ""

    def lines_after(self, text, n):
        return [l for l in self.markers().splitlines() if text in l][n:]

    def stop(self):
        if self.proc.poll() is None:
            try:
                self.shot("final"); self.qmp("quit")
            except Exception:  # noqa: BLE001
                pass
            try:
                self.proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        open(self.p("timeline.txt"), "w").write(self.markers())
