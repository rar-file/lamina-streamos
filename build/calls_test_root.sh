#!/bin/sh
# calls_test_root.sh: test 10's setup inside the VM (root, early boot, via fw_cfg test-root.sh).
# A test camera: vivid (the kernel's virtual video test driver), one capture device whose
# "webcam" input shows a test picture with a moving overlay; lamina-calls finds it by itself.
# A loopback sound card (snd-aloop): what is played on Loopback,0 comes out of Loopback,1, which
# lamina-calls records as "the microphone" (hw:Loopback,1,0). A player plays one long clip
# without a gap (a stopped or mismatched player makes the loopback's capture fail): a 1 kHz tone
# with a loud 10 ms burst ("click") every 2 s, exactly 48 kHz mono S16 on both sides. Before it
# starts, it notes on the test port when each click will play (on the VM's clock), so the
# receiver can measure played -> captured.
modprobe vivid n_devs=1 node_types=0x1 2>/dev/null || echo "test: no vivid"
modprobe snd-aloop index=5 id=Loopback pcm_substreams=1 2>/dev/null || { echo "test: no snd-aloop"; exit 0; }
(
    sleep 3
    python3 - <<'PY'
import math, struct, wave
two = bytearray()
for i in range(96000):                          # 2 s: tone, with the burst at the start
    a = 30000 if i < 480 else 6000
    two += struct.pack("<h", int(a * math.sin(2 * math.pi * 1000 * i / 48000)))
w = wave.open("/run/lamina/mictest.wav", "wb")
w.setnchannels(1); w.setsampwidth(2); w.setframerate(48000)
w.writeframes(bytes(two) * 90)                  # 180 s, no gaps
w.close()
PY
    up=$(cut -d' ' -f1 /proc/uptime)
    if [ -w /dev/virtio-ports/lamina.markers ]; then
        awk -v u="$up" 'BEGIN { for (k = 0; k < 90; k++) printf "LAMINA %s mic test: click %d at %.3f\n", u, k, u + 2 * k }' \
            > /dev/virtio-ports/lamina.markers
    fi
    # diagnosis: both ends of the loopback cable as the kernel sees them, while both should run
    (
        sleep 9
        for c in /proc/asound/Loopback/cable*; do
            [ -r "$c" ] && printf 'LAMINA %s test: aloop %s: %s\n' "$(cut -d' ' -f1 /proc/uptime)" "${c##*/}" \
                "$(tr -s ' \n' ' ' < "$c" | cut -c1-600)" > /dev/virtio-ports/lamina.markers
        done
    ) &
    aplay -q -D hw:Loopback,0,0 /run/lamina/mictest.wav 2>/run/lamina/aplay.err
    printf 'LAMINA %s test: aplay ended (%s): %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$?" \
        "$(tr '\n' ' ' < /run/lamina/aplay.err | cut -c1-300)" > /dev/virtio-ports/lamina.markers
) </dev/null >/dev/null 2>&1 &
exit 0
