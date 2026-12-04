#!/bin/sh
# perf_probe.sh: CI measurement only. Passed into a test VM through QEMU fw_cfg (vmtest.py
# --root-script) and run as root by lamina-override.service early in boot; never part of the image.
# It works in the background and reports, as "perf:" markers on the lamina.markers port:
#   kiosk    every PERF_WIN_S seconds from boot: CPU % (of one core) and memory of the kiosk's
#            cgroup (lamina-stream and its children), so a self-test window can be read off it
#   boot     systemd-analyze, the slowest units, the kiosk's critical chain, kernel stage marks
#   idle     running services and timers, RAM (MemAvailable, per-unit memory), the biggest
#            processes, then CPU per unit over PERF_IDLE_S seconds
# CPU comes from cgroup v2 cpu.stat usage_usec: exact per unit, not sampled.
PERF_REPORT_S=${PERF_REPORT_S:-45}     # seconds after boot for the boot/idle report
PERF_IDLE_S=${PERF_IDLE_S:-30}         # idle CPU window
PERF_WIN_S=${PERF_WIN_S:-5}            # kiosk CPU window
PERF_END_S=${PERF_END_S:-140}          # stop the kiosk sampler
OUT=/dev/virtio-ports/lamina.markers

say() { [ -w "$OUT" ] && printf 'LAMINA %s perf: %s\n' "$(cut -d' ' -f1 /proc/uptime)" "$*" > "$OUT"; return 0; }
up() { cut -d' ' -f1 /proc/uptime | cut -d. -f1; }

# kiosk sampler: CPU and memory of lamina-stream's cgroup, one line per window
(
  exec >/dev/null 2>&1 </dev/null
  k=""
  while [ -z "$k" ] && [ "$(up)" -lt "$PERF_END_S" ]; do
    k=$(ls -d /sys/fs/cgroup/user.slice/user-*.slice/session-*.scope 2>/dev/null | head -1); [ -n "$k" ] || sleep 0.5
  done
  [ -n "$k" ] || exit 0
  prev_u=$(awk '/^usage_usec/ {print $2}' "$k/cpu.stat"); prev_t=$(date +%s%N); t_start=$(up)
  while [ "$(up)" -lt "$PERF_END_S" ] && [ -r "$k/cpu.stat" ]; do
    sleep "$PERF_WIN_S"
    u=$(awk '/^usage_usec/ {print $2}' "$k/cpu.stat"); t=$(date +%s%N)
    m=$(( $(cat "$k/memory.current" 2>/dev/null || echo 0) / 1048576 ))
    say "kiosk cpu $(awk -v du=$((u - prev_u)) -v dt=$(( (t - prev_t) / 1000 )) 'BEGIN {printf "%.1f", du * 100 / dt}')% mem ${m} MB peak $(( $(cat "$k/memory.peak" 2>/dev/null || echo 0) / 1048576 )) MB"
    prev_u=$u; prev_t=$t
  done
) &

# boot + idle report
(
  exec >/dev/null 2>&1 </dev/null
  each() { tag=$1; shift; "$@" 2>&1 | while IFS= read -r l; do say "$tag $l"; done; }
  while [ "$(up)" -lt "$PERF_REPORT_S" ]; do sleep 1; done
  for _ in $(seq 30); do
    s=$(systemctl is-system-running 2>/dev/null); { [ "$s" = running ] || [ "$s" = degraded ]; } && break; sleep 1
  done
  say "system $(systemctl is-system-running 2>/dev/null)"
  each "time" systemd-analyze time
  each "blame" sh -c 'systemd-analyze blame --no-pager | head -30'
  each "chain" systemd-analyze critical-chain --no-pager lamina-kiosk.service
  each "kmsg" sh -c "dmesg | grep -E 'Run /init|EXT4-fs \(.*\): mounted|usb-storage|Freeing unused|Trying to unpack|Freeing initrd' | head -14"
  say "cmdline $(cat /proc/cmdline)"
  say "initrd $(stat -c %s /boot/initrd.img-* 2>/dev/null | head -1) bytes, kernel $(stat -c %s /boot/vmlinuz-* 2>/dev/null | head -1) bytes"
  say "rootfs $(df -m / | awk 'NR==2 {print $3 " MB used"}'), packages $(dpkg-query -f '.\n' -W 2>/dev/null | wc -l)"
  say "running $(systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}' | paste -sd' ')"
  say "timers $(systemctl list-timers --all --no-legend --plain | awk '{print $(NF-1)}' | paste -sd' ')"
  say "procs $(ls -d /proc/[0-9]* | wc -l) processes, $(ps -eLf --no-headers 2>/dev/null | wc -l) threads"
  mem() { awk '/^(MemTotal|MemAvailable|Cached|Shmem|AnonPages):/ {printf "%s %d MB  ", $1, $2/1024}' /proc/meminfo; }
  say "mem $(mem)"
  each "rss" sh -c 'ps -eo rss=,comm= --sort=-rss | head -12 | awk "{printf \"%5.1f MB %s\\n\", \$1/1024, \$2}"'
  units() { for d in /sys/fs/cgroup/system.slice/*.service /sys/fs/cgroup/user.slice/user-*.slice/*; do
              [ -r "$d/cpu.stat" ] && printf '%s %s %s\n' "${d##*/}" "$(awk '/^usage_usec/ {print $2}' "$d/cpu.stat")" "$(cat "$d/memory.current" 2>/dev/null || echo 0)"; done; }
  units > /run/perf.a; t0=$(date +%s%N); sleep "$PERF_IDLE_S"; units > /run/perf.b; t1=$(date +%s%N)
  ms=$(( (t1 - t0) / 1000000 ))
  each "idlecpu" sh -c "awk -v ms=$ms 'NR==FNR {a[\$1]=\$2; next} (\$1 in a) {d=(\$2-a[\$1])/1000; printf \"%7.1f ms/min  %5.2f%%  mem %4d MB  %s\\n\", d*60000/ms, d*100/ms, \$3/1048576, \$1}' /run/perf.a /run/perf.b | sort -nr | head -16"
  say "idle total $(awk -v ms=$ms 'NR==FNR {a[$1]=$2; next} ($1 in a) {s+=($2-a[$1])/1000} END {printf "%.1f ms/min of CPU in all units (%.2f%% of a core)", s*60000/ms, s*100/ms}' /run/perf.a /run/perf.b)"
  say "probe done"
) &
exit 0
