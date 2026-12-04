#!/bin/bash
# ci_sunshine.sh: a real Sunshine on the runner as the CI's "PC" (Linux build, software x264, a
# virtual X screen with a clock ticking on it), so a StreamOS VM can stream, sleep and resume
# against the real thing. CI only.
#   ci_sunshine.sh install       the latest Sunshine for Ubuntu 24.04 (+ Xvfb, PulseAudio)
#   ci_sunshine.sh start         X screen :99 (1280x720), Sunshine with user "lamina" / $SUN_PASS;
#                                SUN_SOUND=pulse: with PulseAudio and sound, =none: no sound server
#                                (CI run 6: with PulseAudio, Sunshine's HTTPS stopped answering for
#                                2 min after a stream start and Sunshine later aborted in libpulse)
#                                Sunshine is started again if it exits (logged), so later tests run
#   ci_sunshine.sh pin PIN [S]   accept pairings with PIN for S s (cloudpc/acceptpin.py)
set -euo pipefail
W=$PWD/work/sunshine
mkdir -p "$W"
case "${1:-}" in
install)
    bash "$(dirname "$0")/get_sunshine.sh"
    sudo apt-get install -y -qq --no-install-recommends "$PWD/dl/sunshine.deb" xvfb x11-apps pulseaudio >/dev/null
    sunshine --version 2>/dev/null | head -2 || true
    ;;
start)
    sudo modprobe uinput || true
    sudo chmod 0666 /dev/uinput /dev/uhid 2>/dev/null || true
    Xvfb :99 -screen 0 1280x720x24 -nolisten tcp > "$W/xvfb.log" 2>&1 &
    sleep 1
    export DISPLAY=:99
    SOUND=${SUN_SOUND:-none}
    if [ "$SOUND" = pulse ]; then
        pulseaudio --start --exit-idle-time=-1 > "$W/pulse.log" 2>&1 || echo "no PulseAudio (no sound in the stream)"
    else
        mkdir -p "$HOME/.config/pulse" && echo "autospawn = no" > "$HOME/.config/pulse/client.conf"
    fi
    xclock -update 5 -geometry 400x400+440+160 > /dev/null 2>&1 &   # something that changes every 5 s
    C=$HOME/.config/sunshine
    mkdir -p "$C"
    cat > "$C/sunshine.conf" <<'EOF'
capture = x11
encoder = software
sw_preset = ultrafast
sw_tune = zerolatency
origin_web_ui_allowed = pc
address_family = ipv4
min_log_level = debug
EOF
    [ "$SOUND" = pulse ] || echo "stream_audio = disabled" >> "$C/sunshine.conf"
    set +x
    sunshine --creds lamina "${SUN_PASS:?}" > "$W/creds.log" 2>&1 || true
    nohup bash -c 'while true; do sunshine; echo "[$(date "+%F %T.%3N")]: CI: Sunshine exited (rc=$?), starting it again"; sleep 1; done' \
        > "$W/sunshine.log" 2>&1 &
    for _ in $(seq 60); do curl -fsS -o /dev/null http://127.0.0.1:47989/serverinfo && break; sleep 1; done
    curl -fsS http://127.0.0.1:47989/serverinfo | head -c 400; echo
    ;;
pin)
    PIN=$2 WAIT=${3:-300} python3 "$(dirname "$0")/../cloudpc/acceptpin.py"
    ;;
*)
    sed -n '2,8p' "$0"; exit 2 ;;
esac
