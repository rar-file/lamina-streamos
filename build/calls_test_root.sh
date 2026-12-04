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
        sleep 4
        # does a plain arecord get the tone (same format as the player, then lamina-calls' own buffer)?
        for bt in 500000 40000; do
            arecord -q -D hw:Loopback,1,0 -f S16_LE -r 48000 -c 1 --buffer-time=$bt -d 1 /run/lamina/rec.wav 2>/run/lamina/rec.err
            printf 'LAMINA %s test: arecord (buffer %s us) exit %s, %s bytes: %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$bt" "$?" \
                "$(stat -c %s /run/lamina/rec.wav 2>/dev/null)" "$(tr '\n' ' ' < /run/lamina/rec.err | cut -c1-200)" \
                > /dev/virtio-ports/lamina.markers
        done
        printf 'LAMINA %s test: kernel %s; hw_params of both ends: %s | %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$(uname -r)" \
            "$(tr '\n' ' ' < /proc/asound/Loopback/pcm0p/sub0/hw_params 2>&1 | cut -c1-200)" \
            "$(tr '\n' ' ' < /proc/asound/Loopback/pcm1c/sub0/hw_params 2>&1 | cut -c1-200)" > /dev/virtio-ports/lamina.markers
        sleep 5
        for c in /proc/asound/Loopback/cable*; do
            [ -r "$c" ] && printf 'LAMINA %s test: aloop %s: %s\n' "$(cut -d' ' -f1 /proc/uptime)" "${c##*/}" \
                "$(tr -s ' \n' ' ' < "$c" | cut -c1-600)" > /dev/virtio-ports/lamina.markers
        done
    ) &
    # the same buffer and period as lamina-calls asks for (40 ms / 10 ms): the loopback refuses to
    # start a capture whose setup differs from the running playback (EIO)
    aplay -q -D hw:Loopback,0,0 --buffer-time=40000 --period-time=10000 /run/lamina/mictest.wav 2>/run/lamina/aplay.err
    printf 'LAMINA %s test: aplay ended (%s): %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$?" \
        "$(tr '\n' ' ' < /run/lamina/aplay.err | cut -c1-300)" > /dev/virtio-ports/lamina.markers
) </dev/null >/dev/null 2>&1 &
exit 0
