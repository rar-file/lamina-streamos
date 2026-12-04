# lamina-conf.sh: sourced by our scripts. The settings in order, later wins:
#   1. /opt/lamina/etc/defaults.conf   every setting with its default (comes with updates)
#   2. /etc/lamina/stream.conf         this laptop's own values (written when the image was built)
#   3. /run/lamina/override.conf       a QEMU test run's overrides (fw_cfg; absent elsewhere)
set -a
for _f in /opt/lamina/etc/defaults.conf /etc/lamina/stream.conf /run/lamina/override.conf; do
    # shellcheck source=/dev/null
    [ -r "$_f" ] && . "$_f"
done
unset _f
set +a
