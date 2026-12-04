#!/bin/bash
# entry.sh (root, PID 1 of a Lamina cloud PC container): the virtual screen, the desktop session,
# Sunshine, Lamina Host and the helpers. Settings come from /run/lamina/config (mounted, root-only):
#   PC_NAME        node name on Lamina Link (lamina-host-cloud...)
#   LINK_SERVER    Lamina Link's address
#   SUN_USER/SUN_PASS   Sunshine's web UI login (the web UI answers inside the container only)
#   USER_PASS      the desktop user's password (sudo; unlocking if the screen is locked)
#   LOCK           on/off: lock the desktop when its Lamina leaves (lid closed / gone 20 s)
#   RES            the screen, default 1920x1200
# The Lamina Link key (first start only) is /run/lamina/key: LAMINA_LINK_HOST_KEY=...
set -u
log() { echo "[$(date '+%F %T')] $*"; }
# shellcheck source=/dev/null
. /run/lamina/config
RES=${RES:-1920x1200}
U=mint
ID=/var/lib/lamina-id
mkdir -p "$ID/hostlink" "$ID/sunshine" /var/log/lamina
[ -n "${USER_PASS:-}" ] && echo "$U:$USER_PASS" | chpasswd

# the user's home lives in a volume; Sunshine's identity and pairings in the identity volume
# (kept when the desktop is reset)
chown "$U:" /home/$U
install -d -o "$U" -g "$U" /home/$U/.config
[ -L /home/$U/.config/sunshine ] || { rm -rf /home/$U/.config/sunshine; ln -s "$ID/sunshine" /home/$U/.config/sunshine; }
# NvFBC (the INTERNAL-ONLY image's patched copy of NVIDIA's libnvidia-fbc) only while the server's
# driver is the version that copy was made from; otherwise X11 capture, and a note
if [ "${LAMINA_CAPTURE:-x11}" = nvfbc ]; then
    kv=$(grep -o '[0-9]\+\.[0-9]\+\.[0-9]\+' /proc/driver/nvidia/version 2>/dev/null | head -1)
    fv=$(ls /usr/lib/x86_64-linux-gnu/libnvidia-fbc.so.*.*.* 2>/dev/null | head -1 | sed 's/.*libnvidia-fbc\.so\.//')
    if [ -z "$kv" ] || [ "$kv" != "$fv" ]; then
        log "NvFBC: the driver is ${kv:-?}, the patched copy ${fv:-none}: X11 capture instead"
        echo "$(date '+%F %T') driver ${kv:-?}, patched NvFBC copy ${fv:-none}: X11 capture" >> "$ID/fbc-fallback.log"
        LAMINA_CAPTURE=x11
    fi
fi
cat > "$ID/sunshine/sunshine.conf" <<EOF
sunshine_name = Cloud PC
capture = ${LAMINA_CAPTURE:-x11}
encoder = nvenc
origin_web_ui_allowed = pc
address_family = ipv4
min_log_level = info
EOF
# the Desktop app sets the screen to the size the Lamina asks for (res.sh), and back afterwards
python3 /opt/lamina/apps.py "$ID/sunshine/apps.json" > /dev/null || log "apps.json: not changed"
chown -R "$U:" "$ID/sunshine"
if [ ! -s "$ID/sunshine/sunshine_state.json" ] && [ -n "${SUN_PASS:-}" ]; then
    runuser -u "$U" -- env HOME=/home/$U sunshine --creds "${SUN_USER:-lamina}" "$SUN_PASS" >/dev/null 2>&1 || true
fi

# devices: the GPU's are world-usable already; input devices Sunshine creates go through uinput
chmod 0666 /dev/uinput 2>/dev/null

# system D-Bus, the screen
mkdir -p /run/dbus && rm -f /run/dbus/pid && dbus-daemon --system --fork
rm -f /tmp/.X0-lock /tmp/.X11-unix/X0
# the screen: on the server's NVIDIA GPU when the container has it (the desktop composites on the
# GPU), else Xorg's dummy driver (software)
XCONF=/etc/X11/lamina-dummy.conf
nv=$(ls -d /sys/bus/pci/drivers/nvidia/0000:* 2>/dev/null | head -1)
if [ -e /dev/nvidiactl ] && [ -n "$nv" ] && [ -f /usr/lib/x86_64-linux-gnu/nvidia/xorg/nvidia_drv.so ]    && [ -f /etc/X11/lamina-nvidia.conf.in ] && [ -f /etc/X11/lamina-edid.bin ]; then
    ldconfig
    bus=${nv##*/}                                   # 0000:01:00.0 -> PCI:1:0:0
    b=$((16#$(echo "$bus" | cut -d: -f2))); d=$((16#$(echo "$bus" | cut -d: -f3 | cut -d. -f1))); f=${bus##*.}
    sed "s/@BUSID@/PCI:$b:$d:$f/" /etc/X11/lamina-nvidia.conf.in > /run/lamina-xorg.conf
    XCONF=/run/lamina-xorg.conf
    log "screen: NVIDIA GPU at $bus"
fi
/usr/lib/xorg/Xorg :0 -config "$XCONF" -noreset -nolisten tcp -novtswitch -sharevts \
    -logfile /var/log/lamina/xorg.log > /var/log/lamina/xorg.out 2>&1 &
for _ in $(seq 50); do [ -e /tmp/.X11-unix/X0 ] && break; sleep 0.2; done
DISPLAY=:0 xrandr -s "$RES" 2>/dev/null || log "screen: no mode $RES"
install -d -o "$U" -g "$U" -m 0700 /run/user/1000

# the desktop and Sunshine, as the user (session.sh restarts Sunshine if it ends)
runuser -u "$U" -- env HOME=/home/$U /opt/lamina/session.sh >> /var/log/lamina/session.log 2>&1 &

# the Lamina's keyboard and mouse: Sunshine makes them with uinput; the bridge types them into the
# virtual screen
python3 /opt/lamina/input_bridge.py >> /var/log/lamina/input.log 2>&1 &

# Sunshine's HTTPS (47984) must answer: restarted after 15 s without an answer
python3 /opt/lamina/watchdog.py >> /var/log/lamina/watchdog.log 2>&1 &

# the Lamina's 5-second stream reports (numbers only), passed on by lamina-hostlink
python3 /opt/lamina/stats_receiver.py >> /var/log/lamina/stats-receiver.log 2>&1 &

# Lamina Host on Lamina Link
LOCKARGS=(-lock-on-leave=false)
[ "${LOCK:-off}" = on ] && LOCKARGS=(-lock-on-leave=true -lock-cmd /opt/lamina/lock.sh)
while true; do
    lamina-hostlink -dir "$ID/hostlink" -hostname "$PC_NAME" -login-server "$LINK_SERVER" \
        -authkey-file /run/lamina/key -stats 127.0.0.1:47901 -target 127.0.0.1 "${LOCKARGS[@]}" \
        -mode-cmd "/opt/lamina/res.sh mode" \
        -log "$ID/hostlink.log" > /var/log/lamina/hostlink.stderr 2>&1
    log "lamina-hostlink ended ($?), again in 5 s"
    sleep 5
done
