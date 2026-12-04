#!/bin/sh
# calls_test_root.sh: test 10's setup inside the VM (root, early boot, via fw_cfg test-root.sh).
# A test camera: vivid (the kernel's virtual video test driver), one capture device whose
# "webcam" input shows a test picture with a moving overlay; lamina-calls finds it by itself.
# A loopback sound card (snd-aloop): what is played on Loopback,0 comes out of Loopback,1, which
# lamina-calls records as "the microphone". A player loops a 4 s clip: a 1 kHz tone with a loud
# 10 ms loud burst ("click") at 0 s and 2 s. Before each loop it notes on the test port when the clicks play (on
# the VM's clock), so the receiver can measure played -> captured.
modprobe vivid n_devs=1 node_types=0x1 2>/dev/null || echo "test: no vivid"
modprobe snd-aloop index=5 id=Loopback pcm_substreams=1 2>/dev/null || { echo "test: no snd-aloop"; exit 0; }
python3 - <<'PY'
import math, struct, wave
w = wave.open("/run/lamina/mictest.wav", "wb")
w.setnchannels(1); w.setsampwidth(2); w.setframerate(48000)
out = bytearray()
for i in range(48000 * 4):
    v = int(6000 * math.sin(2 * math.pi * 1000 * i / 48000))
    if i % 96000 < 480:                      # the "click": 10 ms of the tone at 5x the level
        v = int(30000 * math.sin(2 * math.pi * 1000 * i / 48000))
    out += struct.pack("<h", v)
w.writeframes(bytes(out))
w.close()
PY
(
    sleep 5
    while true; do
        up=$(cut -d' ' -f1 /proc/uptime)
        if [ -w /dev/virtio-ports/lamina.markers ]; then
            awk -v u="$up" 'BEGIN { printf "LAMINA %s mic test: click 0 at %.3f\nLAMINA %s mic test: click 1 at %.3f\n", u, u, u, u + 2 }' \
                > /dev/virtio-ports/lamina.markers
        fi
        aplay -q -D plughw:Loopback,0,0 -B 40000 /run/lamina/mictest.wav 2>/dev/null || sleep 1
    done
) </dev/null >/dev/null 2>&1 &
exit 0
