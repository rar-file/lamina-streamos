#!/bin/bash
# robot_motion.sh: the "Lamina robot" app (CI's robot Lamina, robot.yml): a moving test picture, full
# screen, at the size and rate the robot asks for, for at most 5 minutes (then the app ends).
W=${SUNSHINE_CLIENT_WIDTH:-1920}; H=${SUNSHINE_CLIENT_HEIGHT:-1080}; F=${SUNSHINE_CLIENT_FPS:-60}
export DISPLAY=${DISPLAY:-:0}
# on the GPU screen mpv draws with the GPU; on the software screen with plain X11
vo=${LAMINA_ROBOT_VO:-$(glxinfo -B 2>/dev/null | grep -q "NVIDIA" && echo gpu || echo x11)}
exec timeout 300 mpv --fs --loop=inf --no-audio --no-osc --no-input-default-bindings --really-quiet \
    --vo="$vo" "av://lavfi:testsrc2=size=${W}x${H}:rate=${F}"
