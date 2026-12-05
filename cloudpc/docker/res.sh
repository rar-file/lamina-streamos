#!/bin/bash
# res.sh do|undo: Sunshine's prep command for the Desktop app (runs as the desktop user, before the
# stream starts and after the app ends). The cloud PC's screen takes the size and rate the Lamina
# asks for (SUNSHINE_CLIENT_WIDTH/HEIGHT/FPS), so nothing is scaled or squashed; undo puts the
# default back. A mode the screen does not have yet is added (reduced-blanking timings). The desktop (Cinnamon) lays
# itself out again by itself on the size change: panel at the bottom edge, wallpaper scaled.
export DISPLAY=${DISPLAY:-:0}
# "zoom get" / "zoom set N" (lamina-hostlink, v0.7.8): the desktop's zoom for the Lamina's panel, as
# one JSON line. Cinnamon's text scaling (GTK apps and the panel draw their text and widgets that
# much larger, sharp: no image scaling), the X resources' Xft.dpi (other toolkits) and the pointer's
# size; hostlink gives the zoom from before back when the Lamina has gone.
if [ "${1:-}" = zoom ]; then
    pid=$(pgrep -u mint -x cinnamon | head -1)
    # (read as mint: root in the container may not read another user's environment)
    bus=$(runuser -u mint -- cat "/proc/${pid:-0}/environ" 2>/dev/null | tr '\0' '\n' | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p')
    as_mint() { runuser -u mint -- env DISPLAY=:0 XAUTHORITY=/home/mint/.Xauthority DBUS_SESSION_BUS_ADDRESS="$bus" "$@"; }
    now() { as_mint gsettings get org.cinnamon.desktop.interface text-scaling-factor 2>/dev/null | awk '{printf "%d", $1 * 100 + 0.5}'; }
    [ -n "$bus" ] || { echo '{"found":false,"err":"no Cinnamon session"}'; exit 0; }
    cur=$(now); [ -n "$cur" ] || cur=100
    if [ "${2:-get}" = set ] && [ -n "${3:-}" ]; then
        f=$(awk -v p="$3" 'BEGIN { printf "%.2f", p / 100 }')
        as_mint gsettings set org.cinnamon.desktop.interface text-scaling-factor "$f" 2>/dev/null
        as_mint gsettings set org.cinnamon.desktop.interface cursor-size "$(awk -v p="$3" 'BEGIN { printf "%d", 24 * p / 100 + 0.5 }')" 2>/dev/null
        printf 'Xft.dpi: %d\n' "$(awk -v p="$3" 'BEGIN { printf "%d", 96 * p / 100 + 0.5 }')" | as_mint xrdb -merge 2>/dev/null
        echo "[$(date '+%F %T')] res: zoom: $cur% -> $3%" >> /tmp/res.log 2>/dev/null
        echo "{\"found\":true,\"name\":\"the cloud PC's screen\",\"cur\":$cur,\"rec\":100,\"now\":$(now)}"
    else
        echo "{\"found\":true,\"name\":\"the cloud PC's screen\",\"cur\":$cur,\"rec\":100}"
    fi
    exit 0
fi
log() { echo "[$(date '+%F %T')] res: $*" >> /tmp/res.log 2>/dev/null; chmod 666 /tmp/res.log 2>/dev/null; true; }
W=${SUNSHINE_CLIENT_WIDTH:-1920}; H=${SUNSHINE_CLIENT_HEIGHT:-1200}; F=${SUNSHINE_CLIENT_FPS:-60}
# "mode W H F": lamina-hostlink's -mode-cmd (a Lamina's POST /v1/mode before it starts a stream):
# exit 0 = the screen now has that mode, 3 = it cannot
STRICT=0
if [ "${1:-do}" = mode ]; then
    W=${2:?W}; H=${3:?H}; F=${4:-60}; STRICT=1
    export DISPLAY=:0 XAUTHORITY=${XAUTHORITY:-/home/mint/.Xauthority}
fi
if [ "${1:-do}" = undo ]; then
    W=1920; H=1200; F=60
fi
# sane bounds: the dummy screen's framebuffer is at most 2560x1600 (xorg-dummy.conf)
[ "$W" -ge 640 ] && [ "$W" -le 2560 ] && [ "$H" -ge 480 ] && [ "$H" -le 1600 ] || { log "asked $W x $H: out of range, kept"; exit $((STRICT * 3)); }
[ "$F" -ge 24 ] && [ "$F" -le 240 ] || F=60
OUT=$(xrandr --query | awk '/ connected/{print $1; exit}')
[ -n "$OUT" ] || { log "no screen"; exit $((STRICT * 3)); }
# a mode the screen has (the NVIDIA screen lists them by size, with their rates): the screen takes
# exactly that size, so nothing else is captured
if xrandr --output "$OUT" --mode "${W}x${H}" --rate "$F" --pos 0x0 --fb "${W}x${H}" 2>/dev/null; then
    log "${1:-do}: $OUT is now ${W}x${H} at $F"
    exit 0
fi
# (a mode the GPU screen does not list cannot be added there: NVIDIA validates modes at start)
MODE="${W}x${H}_${F}"
if ! xrandr --query | grep -q "^ *${MODE} "; then
    # CVT reduced-blanking timings (the dummy screen takes any; the pixel clock sets the rate)
    line=$(awk -v w="$W" -v h="$H" -v f="$F" 'BEGIN { ht = w + 160; vt = h + 35;
        printf "%.2f %d %d %d %d %d %d %d %d +hsync -vsync", ht * vt * f / 1e6, w, w + 48, w + 80, ht, h, h + 3, h + 9, vt }')
    # shellcheck disable=SC2086
    [ -n "$line" ] && xrandr --newmode "$MODE" $line 2>/dev/null
    xrandr --addmode "$OUT" "$MODE" 2>/dev/null
fi
if xrandr --output "$OUT" --mode "$MODE" --pos 0x0 --fb "${W}x${H}" 2>/dev/null; then
    log "${1:-do}: $OUT is now $MODE"
else
    if xrandr --output "$OUT" --mode "${W}x${H}" --pos 0x0 --fb "${W}x${H}" 2>/dev/null; then
        log "${1:-do}: $OUT is now ${W}x${H}"
    else
        log "${1:-do}: could not set $MODE"
        exit $((STRICT * 3))
    fi
fi
exit 0
