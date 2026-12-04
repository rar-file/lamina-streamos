#!/bin/sh
# audio_test_root.sh: CI test 2b only. Passed into the test VM through QEMU fw_cfg and run as root
# by lamina-override.service; never part of the image.
#
# The self-test runs with sound left out once a second (LAMINA_SELFTEST_AUDIO_GAP_MS), so low
# latency audio cannot hold up and lamina-stream must switch to classic by itself. Once that
# first self-test is done, restart the kiosk: the second session (same sound card, same "PC")
# must start in classic straight away (the remembered choice).
cat > /run/lamina/audio-test.sh <<'EOT'
#!/bin/sh
m=/dev/virtio-ports/lamina.markers
mark() { printf 'LAMINA %s lamina-test: %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$*" > $m; }
for i in $(seq 400); do
  journalctl -b -o cat 2>/dev/null | grep -q "selftest done" && break
  sleep 0.5
done
sleep 6      # vmtest takes its postponed "connecting" picture 3 s after the self-test: let it
for f in /var/lib/lamina/state/audio-*; do
  [ -f "$f" ] && mark "remembered ${f##*/} = $(cat "$f")"
done
mark "restarting the kiosk (a second session, same sound card and PC)"
systemctl restart lamina-kiosk.service
EOT
systemd-run --no-block --collect --unit=lamina-test-audio -p DefaultDependencies=no sh /run/lamina/audio-test.sh ||
  (setsid sh /run/lamina/audio-test.sh > /dev/null 2>&1 &)
