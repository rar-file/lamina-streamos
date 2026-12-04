#!/bin/bash
# session.sh (the desktop user): D-Bus session, PulseAudio, Cinnamon on :0, and Sunshine (again
# whenever it ends: the watchdog ends it if its HTTPS stops answering).
set -u
log() { echo "[$(date '+%F %T')] $*"; }
export DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/1000 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=X-Cinnamon
eval "$(dbus-launch --sh-syntax)"
echo "$DBUS_SESSION_BUS_ADDRESS" > "$XDG_RUNTIME_DIR/dbus-address"
pulseaudio --start --exit-idle-time=-1 --log-target=stderr 2>> /tmp/pulse.log || log "no PulseAudio"
xset s off -dpms 2>/dev/null
# a cloud PC: no screen blanking or idle lock (it would lock its owner out)
gsettings set org.cinnamon.desktop.screensaver lock-enabled false 2>/dev/null
gsettings set org.cinnamon.desktop.screensaver idle-activation-enabled false 2>/dev/null
gsettings set org.cinnamon.desktop.session idle-delay 0 2>/dev/null
cinnamon-session > /tmp/cinnamon.log 2>&1 &
log "desktop started"
sleep 3
while true; do
    log "Sunshine starting"
    sunshine >> /tmp/sunshine.log 2>&1
    log "Sunshine ended ($?), again in 2 s"
    sleep 2
done
