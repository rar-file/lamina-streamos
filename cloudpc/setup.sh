#!/bin/bash
# lamina-cloudpc-setup (root, inside a Lamina cloud PC, at every boot; lamina-cloudpc.service):
# makes a Linux Mint desktop into a PC a Lamina can stream: Sunshine (software x264, no GPU) in
# the desktop session, and Lamina Host (lamina-hostlink, Linux build) on Lamina Link.
#
# The cloud PC is the Mint ISO (read-only, shared by every cloud PC on the server) + two small
# disks of its own:
#   casper-rw   everything that changed on the desktop (Mint's own "persistent live" overlay);
#               "lamina-cloudpc reset" throws it away = a clean desktop again
#   lamina-id   who it is: its Lamina Link node, Sunshine's identity and pairings; kept on reset,
#               so a reset PC is still the same PC to its Laminas (no new pairing)
set -u
mkdir -p /var/log/lamina
exec >> /var/log/lamina/cloudpc.log 2>&1
# what the owner (and a test) sees: the log, plus the "lamina.cloudpc" port when the VM has one
MARK=/dev/virtio-ports/lamina.cloudpc
say() {
    local l
    l="CLOUDPC $(cut -d' ' -f1 /proc/uptime) $*"
    echo "$l"
    [ -w "$MARK" ] && echo "$l" > "$MARK"
    return 0
}
# shellcheck source=/dev/null
. /etc/lamina-cloudpc/config        # LINK_SERVER PC_NAME SUN_PASS [PIN] [RES]
ID=/var/lib/lamina-id
U=mint
say "setup: start (${PC_NAME})"

# who it is: the identity disk
mkdir -p "$ID"
mountpoint -q "$ID" || mount LABEL=lamina-id "$ID" || say "setup: WARNING no identity disk (identity lives in the overlay)"
mkdir -p "$ID/hostlink" "$ID/sunshine"

# Sunshine, once (it stays in the overlay)
for _ in $(seq 60); do getent hosts archive.ubuntu.com >/dev/null 2>&1 && break; sleep 2; done
say "setup: network $(getent hosts archive.ubuntu.com >/dev/null 2>&1 && echo up || echo DOWN)"
if ! command -v sunshine >/dev/null; then
    t=$(date +%s)
    systemctl stop apt-daily.service apt-daily-upgrade.service unattended-upgrades.service 2>/dev/null
    APT="-o DPkg::Lock::Timeout=120 -o Acquire::Retries=3"
    timeout 600 apt-get $APT update -qq || say "setup: apt update failed ($?)"
    say "setup: package lists ready ($(( $(date +%s) - t )) s)"
    DEBIAN_FRONTEND=noninteractive timeout 900 apt-get $APT install -y -q /opt/lamina-cloudpc/sunshine.deb         || say "setup: FAILED to install Sunshine ($?)"
    say "setup: Sunshine installed in $(( $(date +%s) - t )) s: $(dpkg-query -W -f '${Version}' sunshine 2>/dev/null)"
fi
uid=$(id -u "$U")
HOMEU=$(getent passwd "$U" | cut -d: -f6)
install -d -o "$U" -g "$(id -g "$U")" "$HOMEU/.config"
if [ ! -L "$HOMEU/.config/sunshine" ]; then rm -rf "$HOMEU/.config/sunshine"; ln -s "$ID/sunshine" "$HOMEU/.config/sunshine"; fi
cat > "$ID/sunshine/sunshine.conf" <<EOF
capture = x11
encoder = software
sw_preset = ultrafast
sw_tune = zerolatency
origin_web_ui_allowed = pc
address_family = ipv4
min_log_level = info
EOF
chown -R "$U:" "$ID/sunshine"
if [ ! -s "$ID/sunshine/sunshine_state.json" ]; then
    runuser -u "$U" -- env HOME="$HOMEU" sunshine --creds lamina "$SUN_PASS" >/dev/null 2>&1 || true
fi
modprobe uinput 2>/dev/null; chmod 0666 /dev/uinput /dev/uhid 2>/dev/null

# Lamina Host on Lamina Link (locks the desktop when its Lamina leaves)
if ! systemctl is-active -q lamina-hostlink; then
    systemd-run --unit lamina-hostlink -p Restart=always /usr/local/bin/lamina-hostlink -dir "$ID/hostlink" \
        -hostname "$PC_NAME" -login-server "$LINK_SERVER" -authkey-file /etc/lamina-cloudpc/key -stats "" \
        -target 127.0.0.1 -lock-cmd "loginctl lock-sessions" -log /var/log/lamina/hostlink.log
fi

# Sunshine runs inside the desktop session (it films the X screen)
for _ in $(seq 180); do pgrep -u "$U" -x cinnamon >/dev/null && break; sleep 1; done
pgrep -u "$U" -x cinnamon >/dev/null && say "setup: desktop up" || say "setup: WARNING no Cinnamon session"
sleep 3
runuser -u "$U" -- env DISPLAY=:0 XAUTHORITY="$HOMEU/.Xauthority" xset s off -dpms 2>/dev/null || true
systemctl stop lamina-sunshine 2>/dev/null
systemd-run --unit lamina-sunshine --uid="$uid" --gid="$(id -g "$U")" -p Restart=always \
    --setenv=DISPLAY=:0 --setenv=XAUTHORITY="$HOMEU/.Xauthority" --setenv=XDG_RUNTIME_DIR="/run/user/$uid" \
    --setenv=HOME="$HOMEU" sunshine
for _ in $(seq 60); do curl -fsS -o /dev/null http://127.0.0.1:47989/serverinfo && break; sleep 1; done
say "setup: Sunshine answers: $(curl -fsS http://127.0.0.1:47989/serverinfo 2>/dev/null | grep -o '<hostname>[^<]*' | cut -d'>' -f2)"

# test runs only: accept a pairing with a known PIN (a real cloud PC pairs by copying the pattern),
# and once a Lamina streams: 45 s of a still desktop, then 45 s of a moving picture (numbers for both)
if [ -n "${PIN:-}" ]; then
    SUN_PASS=$SUN_PASS PIN=$PIN python3 /opt/lamina-cloudpc/acceptpin.py &
    command -v mpv >/dev/null || DEBIAN_FRONTEND=noninteractive timeout 600 apt-get -o DPkg::Lock::Timeout=120 install -y -qq mpv >/dev/null 2>&1 || say "setup: no mpv"
    (
        until grep -q "is streaming this PC" /var/log/lamina/hostlink.log 2>/dev/null; do sleep 1; done
        say "phase static"; sleep 45
        runuser -u "$U" -- env DISPLAY=:0 XAUTHORITY="$HOMEU/.Xauthority" mpv --fs --loop=inf --no-audio --vo=x11 \
            "av://lavfi:testsrc2=size=${RES:-1280x720}:rate=30" >/dev/null 2>&1 &
        sleep 3; say "phase motion"; sleep 45
        pkill -u "$U" -x mpv; say "phase done"
    ) &
fi

# numbers for the owner: every 5 s, CPU of Sunshine and of the whole PC, memory in use
python3 - <<'EOF' &
import os, time
def total():
    v = [int(x) for x in open("/proc/stat").readline().split()[1:]]
    return sum(v), v[3] + v[4]
def sun():
    t = 0
    for p in os.listdir("/proc"):
        if p.isdigit():
            try:
                if open(f"/proc/{p}/comm").read().strip() == "sunshine":
                    f = open(f"/proc/{p}/stat").read().rsplit(")", 1)[1].split()
                    t += int(f[11]) + int(f[12])
            except OSError:
                pass
    return t
hz, n = os.sysconf("SC_CLK_TCK"), os.cpu_count()
a, ai = total(); s = sun(); t = time.time()
while True:
    time.sleep(5)
    b, bi = total(); s2 = sun(); t2 = time.time()
    busy = 100.0 * ((b - a) - (bi - ai)) / max(1, b - a) * n          # % of one core
    sp = 100.0 * (s2 - s) / hz / (t2 - t)
    m = dict(l.split(":")[0:2] for l in open("/proc/meminfo"))
    used = (int(m["MemTotal"].split()[0]) - int(m["MemAvailable"].split()[0])) // 1024
    line = f"CLOUDPC {open('/proc/uptime').read().split()[0]} stats cpus={n} cpu_total={busy:.0f}% cpu_sunshine={sp:.0f}% mem_used_mb={used}"
    print(line, flush=True)
    try:
        with open("/dev/virtio-ports/lamina.cloudpc", "w") as m:
            m.write(line + "\n")
    except OSError:
        pass
    a, ai, s, t = b, bi, s2, t2
EOF
say "setup: done"
wait
