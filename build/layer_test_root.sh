#!/bin/sh
# layer_test_root.sh: CI test 9b only. Passed into the test VM through QEMU fw_cfg and run as root
# by lamina-override.service at every start; never part of the image.
#
# Four starts of one test machine (the stage survives the restarts):
#   1. the boot checks only the layer's signature and file list; every file's SHA-256 is checked
#      after the first screen and found clean (a stamp is kept)  -> restart
#   2. after the first screen the stamp matches: no file is hashed at all; then one layer file is
#      changed  -> restart
#   3. the stamp no longer matches: every file is checked after the first screen, and the changed
#      file is found  -> restart
#   4. every file is checked BEFORE anything starts, the changed layer is refused
cat > /run/lamina/layer-test.sh <<'EOT'
#!/bin/sh
S=/var/lib/lamina/test-9b-stage
m=/dev/virtio-ports/lamina.markers
mark() { printf 'LAMINA %s lamina-test: %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$*" > $m; }
waitfor() {
    for _ in $(seq 360); do
        journalctl -b -o cat -t lamina-layer 2>/dev/null | grep -qF -- "$1" && return 0
        sleep 0.5
    done
    mark "timed out waiting for: $1"
    return 1
}
again() {
    # first let lamina-guard pass on lamina-layer's early lines (written before the test port existed)
    for _ in $(seq 120); do
        [ -e /run/lamina/ui/healthy ] && [ ! -e /run/lamina/layer-marks ] && break
        sleep 0.5
    done
    sleep 4             # vmtest takes its "connecting" picture 2 s after the first screen
    echo "$1" > $S; sync; mark "$2; restarting"; systemctl reboot
}
case $(cat $S 2>/dev/null || echo 1) in
1) waitfor "every file checked after the first screen" && again 2 "stage 1 done" ;;
2) waitfor "unchanged since their last full check" || exit 0
   v=$(cat /opt/lamina/VERSION)
   printf '# changed by CI test 9b\n' >> "/var/lib/lamina/layers/$v/etc/defaults.conf"
   again 3 "stage 2: changed a file of v$v" ;;
3) waitfor "(found after start)" && again 4 "stage 3 done" ;;
*) mark "stage 4: final start" ;;
esac
EOT
systemd-run --no-block --collect --unit=lamina-test-layer -p DefaultDependencies=no sh /run/lamina/layer-test.sh ||
  (setsid sh /run/lamina/layer-test.sh > /dev/null 2>&1 &)
