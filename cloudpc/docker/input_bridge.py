#!/usr/bin/env python3
"""input_bridge.py (root): the Lamina's keyboard and mouse into the virtual screen.

Sunshine turns the Lamina's input into virtual devices (uinput). A real X server would read them;
the virtual screen (Xvfb) has no input drivers, so this reads each new input device and types /
moves / clicks the same thing into :0 through the XTEST extension. Devices that existed before it
started (the server's own) are left alone."""
import glob, os, select, sys, time

import evdev
from evdev import ecodes as e
from Xlib import X, display
from Xlib.ext import xtest

os.environ.setdefault("DISPLAY", ":0")


def log(*a):
    print(time.strftime("[%F %T]"), *a, flush=True)


for _ in range(100):
    try:
        d = display.Display()
        break
    except Exception:  # noqa: BLE001
        time.sleep(0.2)
else:
    sys.exit("no display")
scr = d.screen()
W, H = scr.width_in_pixels, scr.height_in_pixels
BUTTONS = {e.BTN_LEFT: 1, e.BTN_MIDDLE: 2, e.BTN_RIGHT: 3, e.BTN_SIDE: 8, e.BTN_EXTRA: 9,
           e.BTN_TOUCH: 1, e.BTN_TOOL_PEN: None, e.BTN_STYLUS: 3}

known = set(glob.glob("/dev/input/event*"))   # the server's own devices
devs = {}                                     # fd -> (device, state)
log(f"bridge up, screen {W}x{H}, ignoring {len(known)} existing devices")


def scan():
    for p in sorted(glob.glob("/dev/input/event*")):
        if p in known:
            continue
        known.add(p)
        try:
            dev = evdev.InputDevice(p)
        except OSError:
            known.discard(p)   # not ready yet: try again next scan
            continue
        caps = dev.capabilities()
        absinfo = {code: info for code, info in caps.get(e.EV_ABS, [])}
        devs[dev.fd] = (dev, {"abs": absinfo, "x": W // 2, "y": H // 2, "moved": False, "hires_v": 0, "hires_h": 0})
        log(f"device {p}: {dev.name}")


def button(n, down):
    if n:
        xtest.fake_input(d, X.ButtonPress if down else X.ButtonRelease, n)


def handle(dev, st, ev):
    if ev.type == e.EV_KEY:
        if ev.code in BUTTONS:
            button(BUTTONS[ev.code], ev.value != 0)
        elif ev.value in (0, 1):                      # 2 = autorepeat: the X server repeats itself
            xtest.fake_input(d, X.KeyPress if ev.value else X.KeyRelease, ev.code + 8)
    elif ev.type == e.EV_REL:
        if ev.code == e.REL_X:
            xtest.fake_input(d, X.MotionNotify, True, x=ev.value, y=0)
        elif ev.code == e.REL_Y:
            xtest.fake_input(d, X.MotionNotify, True, x=0, y=ev.value)
        elif ev.code == e.REL_WHEEL_HI_RES:
            st["hires_v"] += ev.value
            while abs(st["hires_v"]) >= 120:
                n = 4 if st["hires_v"] > 0 else 5
                button(n, True); button(n, False)
                st["hires_v"] -= 120 if st["hires_v"] > 0 else -120
        elif ev.code == e.REL_HWHEEL_HI_RES:
            st["hires_h"] += ev.value
            while abs(st["hires_h"]) >= 120:
                n = 7 if st["hires_h"] > 0 else 6
                button(n, True); button(n, False)
                st["hires_h"] -= 120 if st["hires_h"] > 0 else -120
        elif ev.code == e.REL_WHEEL and e.REL_WHEEL_HI_RES not in dict(dev.capabilities().get(e.EV_REL, [])):
            for _ in range(abs(ev.value)):
                n = 4 if ev.value > 0 else 5
                button(n, True); button(n, False)
    elif ev.type == e.EV_ABS and ev.code in (e.ABS_X, e.ABS_Y, e.ABS_MT_POSITION_X, e.ABS_MT_POSITION_Y):
        info = st["abs"].get(ev.code)
        if not info or info.max <= info.min:
            return
        f = (ev.value - info.min) / (info.max - info.min)
        if ev.code in (e.ABS_X, e.ABS_MT_POSITION_X):
            st["x"] = int(f * (W - 1))
        else:
            st["y"] = int(f * (H - 1))
        st["moved"] = True
        return
    elif ev.type == e.EV_SYN and ev.code == e.SYN_REPORT and st["moved"]:
        xtest.fake_input(d, X.MotionNotify, False, x=st["x"], y=st["y"])
        st["moved"] = False
    else:
        return
    d.flush()


last_scan = 0.0
while True:
    if time.monotonic() - last_scan > 1.0:
        scan()
        last_scan = time.monotonic()
    if not devs:
        time.sleep(0.5)
        continue
    r, _, _ = select.select(list(devs), [], [], 1.0)
    for fd in r:
        dev, st = devs[fd]
        try:
            for ev in dev.read():
                handle(dev, st, ev)
        except OSError:
            log(f"device {dev.path} gone")
            del devs[fd]
            known.discard(dev.path)
