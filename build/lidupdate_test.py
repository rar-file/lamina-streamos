#!/usr/bin/env python3
"""lidupdate_test.py: CI test 16 (v0.7.9): a waiting update starts while the lid is closed, and the
feed is checked after a wake. One VM (S3 sleep, a uinput lid that stays shut over restarts, a
pretend battery: build/feat_test_root.sh), a test feed on the runner (build/testfeed.py: G, a good
next version, then X, a broken one).

  1. the first check finds nothing usable (a tampered manifest), the next one is an hour away
  2. lid closed: it sleeps (no update waiting: no alarm); lid opened after a while: awake, and the
     last check is old enough, so it checks the feed at once: G is downloaded
  3. lid closed: the RTC is set to wake it in AFTER s; with the lid still shut it restarts into G,
     reaches no PC, G is confirmed, and it sleeps again
  4. lid opened: G downloads X; lid closed: it restarts into X, X fails its check, the old G comes
     back by itself, and it sleeps again, the lid shut all along; the failed X is never planned again
  5. the power key: a short press sleeps (as the lid), held 4 s powers off (v0.7.13)

usage: lidupdate_test.py DISK OUTDIR OVERRIDE V G X AFTER
Writes OUTDIR/lidupd-markers.log, -serial.log, -timeline.txt and lidupd-results.json. No screenshots
of anything but StreamOS (the PC is unreachable here).
"""
import json, os, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from featvm import VM  # noqa: E402

disk, out, conf, V, G, X, AFTER = sys.argv[1:8]
AFTER = int(AFTER)
vm = VM(disk, out, "lidupd", conf, "build/feat_test_root.sh")
res = {"rtc_wakes": 0, "qmp_wakes": 0, "steps": []}


def fail(msg):
    vm.log("FAIL: " + msg)
    vm.stop()
    json.dump(res, open(os.path.join(out, "lidupd-results.json"), "w"), indent=1)
    raise SystemExit("lidupdate_test: " + msg)


def seen(text):
    """how often TEXT was said: the marker port, or the journal (a virtio port takes one writer at a
    time, so a line said at the same moment as another one's can miss the port: run 47579847784)"""
    try:
        j = open(vm.p("journal.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        j = ""
    return max(vm.count(text), j.count(text))


def need(text, timeout=90, after=None):
    """TEXT is said (one more time than now, or than AFTER)"""
    n = seen(text) if after is None else after
    t = time.monotonic()
    while seen(text) <= n:
        if time.monotonic() - t > timeout or vm.proc.poll() is not None:
            fail(f"no {text!r} within {timeout} s")
        time.sleep(0.2)
    vm.log(f"ok: {text}")
    res["steps"].append([round(vm.T(), 1), text])


def status():
    try:
        return vm.qmp("query-status").get("return", {}).get("status", "?")
    except Exception:  # noqa: BLE001
        return "?"


def until_status(want, timeout):
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        if status() == want:
            return True
        time.sleep(0.5)
    return False


def asleep(why):
    if not until_status("suspended", 30):
        fail(f"did not go to sleep ({why})")
    vm.log(f"asleep ({why})")
    res["steps"].append([round(vm.T(), 1), "asleep: " + why])


def wait_alarm():
    """asleep with the update alarm set: the RTC wakes the VM (else QMP does, and that is noted)"""
    if until_status("running", AFTER + 25):
        res["rtc_wakes"] += 1
        vm.log("woken by the RTC alarm")
    else:
        res["qmp_wakes"] += 1
        vm.log("the RTC did not wake the VM; waking it over QMP (the lid stays shut)")
        vm.qmp("system_wakeup")


def open_lid():
    vm.send("open")
    time.sleep(0.3)
    vm.qmp("system_wakeup")


try:
    # 1. the first check: a tampered manifest (ignored); the next check is an hour away
    need(f"update: running v{V}", 120)
    need("update: manifest signature bad", 90)
    time.sleep(20)                                    # older than LAMINA_UPDATE_WAKE_AFTER (15 s)

    # 2. a sleep with nothing waiting, then a wake: the feed is checked at once
    vm.send("close")
    need("lid: going to sleep", 30)
    asleep("lid closed, no update waiting")
    if "is ready: waking in" in vm.markers():
        fail("a wake alarm was set with no update waiting")
    time.sleep(8)
    open_lid()
    need("lid: awake", 30)
    need("update: awake again, last check", 30)
    need(f"update: v{G} ready", 120)

    # 3. lid closed with G waiting: the alarm, the restart into G with the lid shut, asleep again
    vm.send("close")
    need(f"update: v{G} is ready: waking in {AFTER} s", 30)
    asleep(f"v{G} waiting")
    wait_alarm()
    need(f"update: restarting into v{G} with the lid closed", 30)
    need(f"layer: trying v{G}", 120)
    # (counted before: lamina-stream says it 60 ms after the updater's line, v0.7.13 run 47706456077)
    n_closed = seen("power: the lid is closed: reaching no PC until it opens")
    need(f"update: started for v{G} with the lid closed", 90)
    need("power: the lid is closed: reaching no PC until it opens", 60, after=n_closed)
    need(f"update: v{G} confirmed (was v{V})", 120)
    need(f"update: v{G} confirmed with the lid closed; sleeping again", 30)
    asleep(f"v{G} confirmed")
    t = vm.markers()
    window = t[t.rfind(f"update: started for v{G} with the lid closed"):t.rfind(f"update: v{G} confirmed with the lid closed")]
    if "connect: " in window or "stream: connected" in window:
        fail(f"a PC was reached while the lid was closed: {[l for l in window.splitlines() if 'connect' in l][:3]}")
    res["steps"].append([round(vm.T(), 1), "no PC reached while the lid was closed"])

    # 4. lid opened: X is downloaded; lid closed: X fails its check, G comes back, asleep again
    time.sleep(5)
    open_lid()
    need("power: the lid is open: on to the PC", 60)
    need(f"update: v{X} ready", 120)
    vm.send("close")
    need(f"update: v{X} is ready: waking in {AFTER} s", 30)
    asleep(f"v{X} waiting")
    wait_alarm()
    need(f"update: restarting into v{X} with the lid closed", 30)
    need(f"layer: trying v{X}", 120)
    need(f"update: started for v{X} with the lid closed", 90)
    need(f"layer: v{X} failed its first start", 150)
    need(f"back on v{G}", 120)
    need(f"update: v{X} did not start properly; back on v{G} with the lid closed; sleeping again", 120)
    asleep(f"v{X} failed, back on v{G}")
    if seen(f"update: restarting into v{X}") != 1:
        fail(f"restarted into the failed v{X} more than once")
    # the failed one is never planned again: lid opened, then closed, it just sleeps (no alarm)
    open_lid()
    need("power: the lid is open: on to the PC", 60)
    n_plan = seen(f"update: v{X} is ready: waking")
    time.sleep(5)
    vm.send("close")
    need("lid: going to sleep", 30)
    asleep(f"nothing waiting after the failed v{X}")
    if seen(f"update: v{X} is ready: waking") != n_plan:
        fail(f"the failed v{X} was planned again")
    res["steps"].append([round(vm.T(), 1), f"the failed v{X} is not planned again"])
    open_lid()

    # v0.7.13: the power key. A short press (the VM's own ACPI power button) sleeps, as the lid
    # does; held 4 s (a test power key) powers off
    time.sleep(5)
    n = seen("power key: short press")
    vm.qmp("system_powerdown")
    need("power key: short press", 30, after=n)
    asleep("the power key's short press")
    time.sleep(3)
    n = seen("lid: awake")
    vm.qmp("system_wakeup")
    need("lid: awake", 30, after=n)
    time.sleep(4)
    n = seen("power key: held 4 s: powering off")
    vm.send("powerkey 5")
    need("power key: held 4 s: powering off", 40, after=n)
finally:
    vm.stop()
    json.dump(res, open(os.path.join(out, "lidupd-results.json"), "w"), indent=1)

print(json.dumps(res, indent=1))
print(f"lid update: restarts with the lid closed into v{G} (confirmed) and v{X} (failed, back on v{G}); "
      f"woken by the RTC {res['rtc_wakes']} of 2 times")
