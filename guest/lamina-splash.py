#!/usr/bin/python3
"""lamina-splash: the only screen StreamOS draws itself (UI design NOT approved: kept plain).

Graphite background, the word "lamina" in the pixel font, one status line. That's all.

It is a tiny Wayland client that speaks the wire protocol directly over the
socket and draws into shared memory (wl_shm): no toolkit, no GPU, only
python3 + python3-pil. Text is rendered with PIL.

Status comes from $XDG_RUNTIME_DIR/lamina/status, one line "<seq>	<text>	<mode>".
  show : the splash is on top. Any Moonlight window that maps (seen on Xwayland as an X11
         MapNotify) is immediately covered again, so Moonlight's own UI never shows.
  hold : stay mapped but stop covering (the stream window is about to appear).
  hide : unmap; the stream is live and fills the screen.
Every new <seq> re-maps the window (cage shows the newest window on top).
"""
import array, mmap, os, select, socket, struct, sys, time

from PIL import Image, ImageDraw, ImageFont

BG, FG, GREY = (0x2C, 0x2D, 0x30), (0xFF, 0xFF, 0xFF), (0x86, 0x86, 0x8B)
SHARE = "/usr/share/lamina"
FONT_WORD = f"{SHARE}/LaminaPixel.ttf"        # "lamina" set in this font IS the wordmark
FONT_TEXT = f"{SHARE}/LaminaPixelSolid.ttf"   # same face, gaps closed, for small text
RUN = os.path.join(os.environ.get("XDG_RUNTIME_DIR", "/tmp"), "lamina")
STATUS = os.path.join(RUN, "status")
MARK = "/dev/virtio-ports/lamina.markers"     # QEMU demo only: boot-time marks for the host


def mark(msg):
    try:
        up = open("/proc/uptime").read().split()[0]
        with open(MARK, "w") as f:
            f.write(f"LAMINA {up} {msg}\n")
    except OSError:
        pass


def healthy():
    """our first screen is up: lamina-guard may keep a just-updated Lamina layer"""
    try:
        with open("/run/lamina/ui/healthy", "w") as f:
            f.write("splash shown (compositor path)\n")
    except OSError:
        pass


# ---------------------------------------------------------------- wire format
def u32(v): return struct.pack("<I", v)
def i32(v): return struct.pack("<i", v)
def wstr(s):
    b = s.encode() + b"\0"
    return u32(len(b)) + b + b"\0" * (-len(b) % 4)


class Wayland:
    def __init__(self):
        path = os.path.join(os.environ["XDG_RUNTIME_DIR"], os.environ.get("WAYLAND_DISPLAY", "wayland-0"))
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(path)
        self.next = 2                    # 1 = wl_display
        self.kind = {1: "display"}
        self.inbuf = b""
        self.globals = {}
        self.done = set()

    def new(self, kind):
        i = self.next; self.next += 1; self.kind[i] = kind; return i

    def send(self, obj, op, args=b"", fd=None):
        msg = u32(obj) + u32(((8 + len(args)) << 16) | op) + args
        if fd is None:
            self.sock.sendall(msg)
        else:
            self.sock.sendmsg([msg], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [fd]))])

    def roundtrip(self, handler):
        cb = self.new("callback")
        self.send(1, 0, u32(cb))            # wl_display.sync
        while cb not in self.done:
            self.dispatch(handler, block=True)

    def dispatch(self, handler, block=False, timeout=None):
        if not block:
            r, _, _ = select.select([self.sock], [], [], timeout)
            if not r:
                return
        data = self.sock.recv(65536)
        if not data:
            raise SystemExit("compositor closed the connection")
        self.inbuf += data
        while len(self.inbuf) >= 8:
            obj, so = struct.unpack_from("<II", self.inbuf)
            size, op = so >> 16, so & 0xFFFF
            if len(self.inbuf) < size:
                break
            payload, self.inbuf = self.inbuf[8:size], self.inbuf[size:]
            kind = self.kind.get(obj)
            if kind == "display" and op == 0:        # error
                oid, code = struct.unpack_from("<II", payload)
                n = struct.unpack_from("<I", payload, 8)[0]
                raise SystemExit(f"wayland error obj={oid} code={code}: {payload[12:12+n-1].decode()}")
            if kind == "callback" and op == 0:
                self.done.add(obj)
            elif kind == "registry" and op == 0:
                name = struct.unpack_from("<I", payload)[0]
                n = struct.unpack_from("<I", payload, 4)[0]
                iface = payload[8:8 + n - 1].decode()
                ver = struct.unpack_from("<I", payload, 8 + n + (-n % 4))[0]
                self.globals[iface] = (name, ver)
            else:
                handler(kind, obj, op, payload)

    def bind(self, registry, iface, kind, version):
        name, ver = self.globals[iface]
        oid = self.new(kind)
        self.send(registry, 0, u32(name) + wstr(iface) + u32(min(ver, version)) + u32(oid))
        return oid


# ---------------------------------------------------------------- drawing
def fit(text, font, maxw):
    while font.getlength(text) > maxw and len(text) > 4:
        text = text[:-4] + "..."
    return text


def render(w, h, status):
    """One frame: graphite, 'lamina', one status line. Sizes are multiples of 10 px
    so every pixel-font cell lands on whole screen pixels."""
    img = Image.new("RGB", (w, h), BG)
    d = ImageDraw.Draw(img)
    word_px = max(40, int(h * 0.11) // 10 * 10)          # 720p -> 70 px (7 px cells)
    text_px = max(20, int(h * 0.035) // 10 * 10)         # 720p -> 20 px, 1080p -> 30 px
    fw = ImageFont.truetype(FONT_WORD, word_px)
    ft = ImageFont.truetype(FONT_TEXT, text_px)
    word = "lamina"
    ww = fw.getlength(word)
    wy = int(h * 0.44) - word_px // 2
    d.text(((w - ww) // 2, wy), word, font=fw, fill=FG)
    status = fit(status.replace("…", "..."), ft, w * 0.9)
    sw = ft.getlength(status)
    d.text(((w - sw) // 2, wy + int(word_px * 1.6)), status, font=ft, fill=GREY)
    return img.tobytes("raw", "BGRX")                    # = wl_shm XRGB8888 in memory


def read_status():
    try:
        parts = open(STATUS, encoding="utf-8").readline().rstrip("\n").split("\t") + ["", "", ""]
        return parts[0], parts[1], (parts[2] or "show")
    except OSError:
        return "0", "Starting...", "show"


# ---------------------------------------------------------------- main
def main():
    wl = Wayland()
    reg = wl.new("registry")
    wl.send(1, 1, u32(reg))                              # wl_display.get_registry
    wl.roundtrip(lambda *a: None)
    comp = wl.bind(reg, "wl_compositor", "compositor", 4)
    shm = wl.bind(reg, "wl_shm", "shm", 1)
    wm = wl.bind(reg, "xdg_wm_base", "wm_base", 1)
    seat = wl.bind(reg, "wl_seat", "seat", 1) if "wl_seat" in wl.globals else None

    st = {"size": (0, 0), "serial": None, "win": None, "pointer": None}

    def on_event(kind, obj, op, p):
        if kind == "wm_base" and op == 0:                 # ping -> pong
            wl.send(wm, 3, p[:4])
        elif kind == "toplevel" and op == 0:              # configure(w, h, states)
            w, h = struct.unpack_from("<ii", p)
            if w > 0 and h > 0:
                st["size"] = (w, h)
        elif kind == "xdg_surface" and op == 0:           # configure(serial)
            st["serial"] = struct.unpack_from("<I", p)[0]
        elif kind == "seat" and op == 0:                  # capabilities
            if struct.unpack_from("<I", p)[0] & 1 and st["pointer"] is None:
                st["pointer"] = wl.new("pointer")
                wl.send(seat, 0, u32(st["pointer"]))
        elif kind == "pointer" and op == 0:               # enter -> hide the cursor
            serial = struct.unpack_from("<I", p)[0]
            wl.send(st["pointer"], 0, u32(serial) + u32(0) + i32(0) + i32(0))

    pool = {"size": None}

    def buffer_for(w, h):
        if pool["size"] != (w, h):
            n = w * h * 4
            fd = os.memfd_create("lamina-splash", os.MFD_CLOEXEC)
            os.ftruncate(fd, n)
            pool["mem"] = mmap.mmap(fd, n)
            pid = wl.new("pool")
            wl.send(shm, 0, u32(pid) + i32(n), fd=fd)     # wl_shm.create_pool
            os.close(fd)
            bid = wl.new("buffer")
            wl.send(pid, 0, u32(bid) + i32(0) + i32(w) + i32(h) + i32(w * 4) + u32(1))  # XRGB8888
            pool.update(size=(w, h), buffer=bid, drawn=None)
        return pool["buffer"]

    def map_window(text):
        if st["win"]:
            surf, xs, tl = st["win"]
            wl.send(tl, 0); wl.send(xs, 0); wl.send(surf, 0)   # destroy old -> new one maps on top
        surf = wl.new("surface"); wl.send(comp, 0, u32(surf))
        xs = wl.new("xdg_surface"); wl.send(wm, 2, u32(xs) + u32(surf))
        tl = wl.new("toplevel"); wl.send(xs, 1, u32(tl))
        wl.send(tl, 2, wstr("lamina")); wl.send(tl, 3, wstr("lamina-splash"))
        wl.send(surf, 6)                                   # commit (no buffer) -> configure
        st["serial"] = None
        while st["serial"] is None:
            wl.dispatch(on_event, block=True)
        wl.send(xs, 4, u32(st["serial"]))                  # ack_configure (xdg_surface opcode 4)
        w, h = st["size"] if st["size"] != (0, 0) else (1280, 720)
        buf = buffer_for(w, h)
        if pool["drawn"] != text:
            pool["mem"].seek(0); pool["mem"].write(render(w, h, text)); pool["drawn"] = text
        wl.send(surf, 1, u32(buf) + i32(0) + i32(0))       # attach
        wl.send(surf, 2, i32(0) + i32(0) + i32(w) + i32(h))  # damage
        wl.send(surf, 6)                                   # commit
        st["win"] = (surf, xs, tl)
        wl.roundtrip(on_event)

    def unmap_window():
        if st["win"]:
            surf, xs, tl = st["win"]
            wl.send(tl, 0); wl.send(xs, 0); wl.send(surf, 0)
            st["win"] = None
            wl.roundtrip(on_event)

    # Watch Xwayland (where Moonlight's Qt windows live) for windows being mapped.
    xd = X = None
    try:
        from Xlib import display as xdisplay, X
        xd = xdisplay.Display()
        xd.screen().root.change_attributes(event_mask=X.SubstructureNotifyMask)
        xd.flush()
    except Exception as e:                                # no X: nothing to cover
        print("lamina-splash: no X11 watch:", e, file=sys.stderr, flush=True)
        xd = None

    seq, text, mode = read_status()
    if mode != "hide":
        map_window(text)
        mark(f"splash shown: {text}")
        healthy()
    due = []                                              # pending re-raises (monotonic times)
    while True:
        fds = [wl.sock] + ([xd.fileno()] if xd else [])
        r, _, _ = select.select(fds, [], [], 0.2)
        if wl.sock in r:
            wl.dispatch(on_event, block=True)
        if xd is not None:
            while xd.pending_events():
                ev = xd.next_event()
                if ev.type == X.MapNotify and mode == "show":
                    t = time.monotonic()                  # cover it now and again once cage maps it
                    due += [t + 0.05, t + 0.3, t + 0.8, t + 2.0]
        nseq, ntext, nmode = read_status()
        if nseq != seq:
            seq, text, mode = nseq, ntext, nmode
            if mode == "hide":
                unmap_window(); mark("splash hidden")
            else:
                map_window(text); mark(f"splash shown: {text}")
        if due and time.monotonic() >= due[0]:
            due = [t for t in due if t > time.monotonic()]
            if mode == "show":
                map_window(text)


if __name__ == "__main__":
    main()
