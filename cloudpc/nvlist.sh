#!/bin/bash
# list the NVIDIA 595 userspace files (for bind mounts into the cloud PC container)
pkgs=$(dpkg-query -W -f '${Package}\n' 2>/dev/null | grep -E 'nvidia.*595|595.*nvidia' | grep -v -E 'kernel|firmware|modules|dkms|source')
for p in $pkgs; do dpkg -L "$p" 2>/dev/null; done | sort -u | while read -r f; do
    { [ -f "$f" ] || [ -L "$f" ]; } || continue
    case "$f" in /usr/share/doc/*|/usr/share/man/*|/usr/src/*|/lib/modules/*|/usr/lib/modules/*|*/firmware/*|/etc/modprobe.d/*|/usr/share/lintian/*|*/systemd/*|/usr/share/bug/*|/usr/bin/*|/usr/sbin/*|/etc/init.d/*|/lib/udev/*|/usr/lib/udev/*) continue;; esac
    echo "$f"
done
