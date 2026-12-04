#!/bin/bash
# feat_overlay.sh DISK: put this branch's new parts onto a StreamOS disk image built by build.yml
# (the "usb" artifact of a green run), for the feature tests, without rebuilding the whole image:
# the engine from work/me-root (build_me.sh with this branch's patches), our scripts and units.
# The same files and settings go into provision.sh for real builds.
set -euxo pipefail
DISK=$1
M=""
if [[ "$DISK" == *.qcow2 ]]; then
    sudo modprobe nbd max_part=16
    sudo qemu-nbd --connect=/dev/nbd0 -f qcow2 "$DISK"
    DEV=/dev/nbd0
    trap 'sudo umount "$M" 2>/dev/null || true; sudo qemu-nbd --disconnect /dev/nbd0 || true' EXIT
else                      # a raw disk (the usb artifact): a loop device with its partitions
    DEV=$(sudo losetup -fP --show "$DISK")
    trap 'sudo umount "$M" 2>/dev/null || true; sudo losetup -d "$DEV" || true' EXIT
fi
for _ in $(seq 20); do lsblk -ln "$DEV" | grep -q part && break; sudo partprobe "$DEV" || true; sleep 0.5; done
lsblk -o NAME,SIZE,FSTYPE,LABEL "$DEV"
ROOTP=""
for p in "$DEV"p*; do [ "$(sudo blkid -o value -s TYPE "$p" 2>/dev/null)" = ext4 ] && { ROOTP=$p; break; }; done
[ -n "$ROOTP" ] || { echo "no ext4 root partition on $DEV"; exit 1; }
M=$(mktemp -d)
sudo mount "$ROOTP" "$M"
cat "$M/etc/debian_version"

# the engine (lamina-stream) with this branch's patches
if [ -d work/me-root/usr/local ]; then
    sudo cp -a work/me-root/usr/local/. "$M/usr/local/"
    sudo chown -R root:root "$M/usr/local"
    sudo chroot "$M" ldconfig
    sudo chroot "$M" sh -c 'for f in /usr/local/bin/moonlight /usr/local/lib/*.so*; do ldd "$f" | grep "not found" && exit 1; done; true'
fi
# our scripts and units
sudo install -m 0755 guest/lamina-link guest/lamina-power guest/lamina-linecheck "$M/usr/lib/lamina/"
sudo install -m 0644 guest/lamina-power.service "$M/etc/systemd/system/"
sudo ln -sf /etc/systemd/system/lamina-power.service "$M/etc/systemd/system/multi-user.target.wants/lamina-power.service"
# the lid is lamina-power's (logind would announce the sleep and NetworkManager would take the
# network down and up around it)
sudo install -d "$M/etc/systemd/logind.conf.d"
printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' |
    sudo tee "$M/etc/systemd/logind.conf.d/91-lamina-lid.conf" >/dev/null
sudo python3 -m py_compile "$M/usr/lib/lamina/lamina-power" "$M/usr/lib/lamina/lamina-linecheck"
sudo rm -rf "$M/usr/lib/lamina/__pycache__"
bash -n guest/lamina-link
ls -la "$M/usr/lib/lamina" "$M/usr/local/bin"
