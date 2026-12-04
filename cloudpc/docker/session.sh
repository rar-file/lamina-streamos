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
# Mint's default wallpaper, unless the user has picked one that exists
cur=$(gsettings get org.cinnamon.desktop.background picture-uri 2>/dev/null | tr -d "'")
f=${cur#file://}
if [ -z "$f" ] || [ ! -e "$f" ] || [ "${f#/usr/share/themes/Adwaita}" != "$f" ]; then
    for bg in /usr/share/backgrounds/linuxmint/default_background.jpg /usr/share/backgrounds/linuxmint/sele_ring.jpg; do
        [ -e "$bg" ] && { gsettings set org.cinnamon.desktop.background picture-uri "file://$bg"; break; }
    done
fi
cinnamon-session > /tmp/cinnamon.log 2>&1 &
log "desktop started"
# The desktop-icons window (nemo-desktop) started with the session keeps the compositor redrawing
# the whole screen (a core busy at idle, seen on ai); started again once the desktop has settled,
# it is quiet. cinnamon-session starts it again by itself.
(
    sleep 20
    pkill -u "$(id -u)" -x nemo-desktop && log "nemo-desktop restarted once (idle redraw)"
) &
sleep 3
while true; do
    log "Sunshine starting"
    sunshine >> /tmp/sunshine.log 2>&1
    log "Sunshine ended ($?), again in 2 s"
    sleep 2
done
