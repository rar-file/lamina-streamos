#!/bin/bash
# res.sh do|undo: Sunshine's prep command for the Desktop app (runs as the desktop user, before the
# stream starts and after the app ends). The cloud PC's screen takes the size and rate the Lamina
# asks for (SUNSHINE_CLIENT_WIDTH/HEIGHT/FPS), so nothing is scaled or squashed; undo puts the
# default back. A mode the screen does not have yet is added (reduced-blanking timings). The desktop (Cinnamon) lays
# itself out again by itself on the size change: panel at the bottom edge, wallpaper scaled.
export DISPLAY=${DISPLAY:-:0}
log() { echo "[$(date '+%F %T')] res: $*" >> /tmp/res.log; }
W=${SUNSHINE_CLIENT_WIDTH:-1920}; H=${SUNSHINE_CLIENT_HEIGHT:-1200}; F=${SUNSHINE_CLIENT_FPS:-60}
if [ "${1:-do}" = undo ]; then
    W=1920; H=1200; F=60
fi
# sane bounds: the dummy screen's framebuffer is at most 2560x1600 (xorg-dummy.conf)
[ "$W" -ge 640 ] && [ "$W" -le 2560 ] && [ "$H" -ge 480 ] && [ "$H" -le 1600 ] || { log "asked $W x $H: out of range, kept"; exit 0; }
[ "$F" -ge 24 ] && [ "$F" -le 240 ] || F=60
OUT=$(xrandr --query | awk '/ connected/{print $1; exit}')
[ -n "$OUT" ] || { log "no screen"; exit 0; }
# a mode the screen has (the NVIDIA screen lists them by size, with their rates): the screen takes
# exactly that size, so nothing else is captured
if xrandr --output "$OUT" --mode "${W}x${H}" --rate "$F" --pos 0x0 --fb "${W}x${H}" 2>/dev/null; then
    log "${1:-do}: $OUT is now ${W}x${H} at $F"
    exit 0
fi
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
    xrandr --output "$OUT" --mode "${W}x${H}" 2>/dev/null && log "${1:-do}: $OUT is now ${W}x${H}" || log "${1:-do}: could not set $MODE"
fi
exit 0
