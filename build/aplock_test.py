#!/usr/bin/env python3
"""aplock_test.py: CI test 17 (v0.7.9): lamina-netd's access point lock over restarts, on a
simulated Wi-Fi (build/aplock_test_root.sh: mac80211_hwsim, the access point "Lamina Test", a saved
profile that joins by itself).

  boot 1  joins, netd locks the profile to the access point (no background scans) and reconnects once
  boot 2  joins by itself: the lock is still on the profile (kept from before), nothing to redo
  then    the lock is taken off the profile by hand (what an older version did at its start)
  boot 3  joins by itself: netd finds the lock missing and sets it again on this connection

usage: aplock_test.py DISK OUTDIR OVERRIDE
Numbers only (no screenshots needed): OUTDIR/aplock-journal.log, aplock-results.json."""
import json, os, re, sys, time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from featvm import VM  # noqa: E402

disk, out, conf = sys.argv[1:4]
vm = VM(disk, out, "aplock", conf, "build/aplock_test_root.sh", nics=[])
res = {"boots": []}


def journal():
    try:
        return open(vm.p("journal.log"), encoding="utf-8", errors="replace").read()
    except OSError:
        return ""


def wait_j(text, n, timeout):
    """the journal has TEXT more than N times; else fail"""
    t = time.monotonic()
    while time.monotonic() - t < timeout:
        if journal().count(text) > n:
            vm.log(f"ok: {text} (#{n + 1})")
            return
        time.sleep(0.5)
    fail(f"{text!r} (#{n + 1}) not in the journal within {timeout} s")


def fail(msg):
    vm.log("FAIL: " + msg)
    vm.stop()
    json.dump(res, open(os.path.join(out, "aplock-results.json"), "w"), indent=1)
    raise SystemExit("aplock_test: " + msg)


def boot_part(k):
    """the journal of the k-th start (1-based): from its netd start line to the next"""
    j = journal()
    starts = [m.start() for m in re.finditer(r"lamina-netd\[\d+\]: (DSCP EF|nft rules not loaded)", j)]
    if len(starts) < k:
        return ""
    a = j.rfind("\n", 0, starts[k - 1]) + 1
    b = starts[k] if len(starts) > k else len(j)
    return j[a:b]


def secs(line):
    m = re.match(r"\[\s*([0-9.]+)\]", line)
    return float(m.group(1)) if m else None


def summary(k):
    part = boot_part(k)
    joined = next((secs(l) for l in part.splitlines() if "wlan0" in l and "Activation: successful" in l), None)
    lock = next((secs(l) for l in part.splitlines() if "access point lock in place" in l), None)
    b = {"boot": k, "joined_s": joined, "lock_in_place_s": lock,
         "locked_anew": "locking to access point" in part, "kept_from_before": "access point locks kept from before" in part,
         "missing_set_again": "access point lock missing on this connection" in part}
    res["boots"].append(b)
    vm.log(f"boot {k}: {b}")
    return b


NETD = "lamina-netd"
try:
    # boot 1: join, lock, reconnect once
    wait_j("lamina-netd[", 0, 150)
    wait_j("locking to access point", 0, 150)
    wait_j("access point lock in place", 0, 90)
    b1 = summary(1)
    # boot 2: the lock is kept, nothing to redo
    time.sleep(3)
    vm.send("reboot")
    wait_j("access point locks kept from before: 1", 0, 180)
    wait_j("access point lock in place", 1, 120)
    b2 = summary(2)
    if b2["locked_anew"] or b2["missing_set_again"]:
        fail(f"boot 2 had to lock again: {b2}")
    # the lock taken off by hand, then boot 3: set again on the connection
    vm.send("unlock")
    wait_j("access point lock taken off by hand (rc 0)", 0, 30)
    time.sleep(2)
    vm.send("reboot")
    wait_j("access point lock missing on this connection (none", 0, 180)
    wait_j("locking to access point", 1, 60)
    wait_j("access point lock in place", 2, 90)
    b3 = summary(3)
finally:
    vm.stop()
    json.dump(res, open(os.path.join(out, "aplock-results.json"), "w"), indent=1)

print(json.dumps(res, indent=1))
d2 = (b2["lock_in_place_s"] or 0) - (b2["joined_s"] or 0)
print(f"access point lock: set at the first join; present after the autoconnect of the next start "
      f"({d2:.1f} s after joining, kept from before); set again at the start after it was taken off")
