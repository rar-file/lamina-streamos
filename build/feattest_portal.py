#!/usr/bin/env python3
"""feattest_portal.py: the hotel/cafe Wi-Fi login page (captive portal), in one VM boot.

A laptop with only Wi-Fi (build/portal_test_root.sh: the simulated open network "Lamina Cafe" whose
every request goes to its login page until Connect is pressed). The Wi-Fi screen comes up by
itself; we join "Lamina Cafe" like a person would; then:
  - the login page must be found (lamina-portal's HTTP probe) and open by itself in the Lamina frame,
  - the browser's sandbox must keep Lamina Link out of its reach,
  - pressing Connect (Enter: the page's button has the focus) puts the laptop online, and the
    window must close by itself and lamina-stream must take the screen back.
Screenshots: OUTDIR/portal-*.png (the frame around the CI's own fake login page).

usage: feattest_portal.py DISK OUTDIR"""
import json, os, sys, time
from featvm import VM

disk, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
conf = os.path.join(out, "override-portal.conf")
open(conf, "w").write("LAMINA_LINK=off\nLAMINA_HOST=192.0.2.1\nLAMINA_PC_LABEL=\nLAMINA_PORTAL_PROBE=http://10.78.0.1/nm\n")
res, bad = {}, []


def check(name, ok, detail=""):
    res.setdefault("checks", {})[name] = {"ok": bool(ok), "detail": detail}
    print(f"{'PASS' if ok else 'FAIL'} {name} {detail}", flush=True)
    if not ok:
        bad.append(name)


def brightness(vm, name):
    """mean brightness 0-255 of what is on the screen now (QEMU's raw PPM screendump, sampled)"""
    path = vm.p(name + ".ppm")
    vm.qmp("screendump", filename=path)
    for _ in range(20):
        if os.path.exists(path) and os.path.getsize(path) > 100:
            break
        time.sleep(0.1)
    try:
        data = open(path, "rb").read().split(b"\n", 3)[3]      # P6, w h, max, pixels
        os.remove(path)
    except (OSError, IndexError):
        return -1
    sample = data[::101]
    return round(sum(sample) / max(1, len(sample)), 1)


def press(vm, k, shift=False):
    vm.qmp("send-key", keys=([{"type": "qcode", "data": "shift"}] if shift else []) + [{"type": "qcode", "data": k}], **{"hold-time": 60})
    time.sleep(0.15)


vm = VM(disk, out, "portal", conf, "build/portal_test_root.sh", nics=[])
try:
    # v0.7.5: the browser and ModemManager come as extras (systemd-sysext on /usr), merged at boot
    inuse = vm.wait("extras: in use:", 0, 90)
    line = vm.last("extras: in use:")
    check("extras merged at boot: lamina-web and lamina-modem", inuse is not None and "lamina-web" in line and "lamina-modem" in line,
          line.split("extras: ", 1)[-1] if line else "")
    g4 = vm.wait("4g: the Lamina 4G profile is in place", 0, 60)
    check("4G: the Lamina 4G profile is in NetworkManager, ModemManager running",
          g4 is not None and "(1 in NetworkManager; ModemManager active)" in vm.last("4g: the Lamina 4G profile"),
          vm.last("4g: ").split("4g: ", 1)[-1])
    shown = vm.wait("wifi screen shown (no network)", 0, 120)
    check("no network: the Wi-Fi screen came up", shown is not None)
    t = time.monotonic()
    while "Lamina Cafe" not in vm.last("wifi list:") and time.monotonic() - t < 60:
        time.sleep(0.3)
    line = vm.last("wifi list:")
    names = [n.split(" (")[0].strip() for n in line.split(": ", 2)[-1].split(" | ")] if ":" in line else []
    vm.log(f"networks on screen: {names}")
    for _ in range(names.index("Lamina Cafe") if "Lamina Cafe" in names else 0):
        press(vm, "down")
    time.sleep(0.5)
    press(vm, "ret")                                       # an open network: nothing to type
    joined = vm.wait("wifi: connected to Lamina Cafe", 0, 60)
    check("joined the cafe Wi-Fi", joined is not None)
    found = vm.wait("portal: portal, login page at", 0, 60)
    check("login page found by the HTTP probe", found is not None, vm.last("portal: portal").split("portal: ", 1)[-1])
    aside = vm.wait("stepping aside", 0, 60)
    sand = vm.wait("portal: sandbox on", 0, 60)
    check("browser sandbox: Lamina Link unreachable", sand is not None and "unreachable" in vm.last("portal: sandbox on"),
          vm.last("portal: sandbox on").split("portal: ", 1)[-1])
    opened = vm.wait("portal: browser open", 0, 30)
    served = vm.wait("portal-sim: login page served", 0, 60)
    check("the login page opened by itself", opened is not None and served is not None,
          f"{(served - found):.1f} s after it was found" if served and found else "")
    res["found_to_page_s"] = round(served - found, 1) if served and found else None
    time.sleep(6); vm.shot("page")
    lum = brightness(vm, "page")                           # the page drawn, not a black screen (CI 47445526481)
    check("the login page is on the screen (not black)", lum > 60, f"mean brightness {lum}")
    t_key = time.monotonic()
    press(vm, "ret")                                       # Connect has the focus
    online = vm.wait("portal-sim: Connect pressed", 0, 20)
    closed = vm.wait("portal: login page closed (online)", 0, 30)
    check("Connect -> online -> the window closed by itself", online is not None and closed is not None,
          f"{(closed - t_key):.1f} s after Connect" if closed else "")
    res["connect_to_closed_s"] = round(closed - t_key, 1) if closed else None
    back = vm.wait("splash shown", vm.count("splash shown"), 30) if closed else None
    check("lamina-stream has the screen again", back is not None or vm.wait("session started", 1, 5) is not None)
    time.sleep(3); vm.shot("after")
except Exception as e:  # noqa: BLE001
    bad.append(f"harness: {type(e).__name__}: {e}")
finally:
    vm.stop()
    res["bad"] = bad
    open(os.path.join(out, "portal-results.json"), "w").write(json.dumps(res, indent=1) + "\n")
    print(json.dumps(res, indent=1))
    print("FAIL: " + "; ".join(bad) if bad else "done", flush=True)
    sys.exit(1 if bad else 0)
