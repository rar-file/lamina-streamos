#!/bin/bash
# provision.sh: turns the stock Debian 13 "generic" cloud image into StreamOS.
# Runs INSIDE the image under virt-customize (a chroot: no running systemd, no cloud-init).
# Inputs (env): LAMINA_HOST LAMINA_LABEL LAMINA_RES LAMINA_FPS LAMINA_BITRATE
# Expects: /root/guest (this folder), /root/debs (offline apt repo), /root/layer (the Lamina layer
#          package: layer-<v>.tar.xz + its signed manifest), /root/ts-root (Tailscale's unit).
set -euxo pipefail
mkdir -p /var/lib/lamina
exec > >(tee /var/lib/lamina/provision.log) 2>&1
G=/root/guest
export DEBIAN_FRONTEND=noninteractive

echo "== image facts"
cat /etc/debian_version
dpkg -l | grep -E 'netplan|ifupdown|systemd-networkd|systemd-resolved|network-manager|cloud-init|grub-(pc|efi)|shim|linux-image|initramfs' || true
ls -la /etc/netplan /etc/network /etc/systemd/network /etc/default/grub.d 2>&1 || true
grep -rH '^MODULES' /etc/initramfs-tools/ 2>&1 || true
lsblk -o NAME,SIZE,PARTTYPENAME,FSTYPE,MOUNTPOINT 2>&1 || true
df -h / /boot/efi 2>&1 || true

echo "== packages"
echo 'APT::Install-Recommends "false";' > /etc/apt/apt.conf.d/90lamina-norecommends
echo 'man-db man-db/auto-update boolean false' | debconf-set-selections || true
PKGLIST="$G/packages.txt"; [ -f /root/debs/packages.txt ] && PKGLIST=/root/debs/packages.txt
PKGS=$(grep -E '^[a-z0-9]' "$PKGLIST" | paste -sd' ')
if [ -f /root/debs/Packages ]; then
    # OFFLINE: install from the .debs fetched on the runner (no network in the build appliance)
    mkdir -p /root/apt-off
    mv /etc/apt/sources.list.d/* /root/apt-off/ 2>/dev/null || true
    [ -e /etc/apt/sources.list ] && mv /etc/apt/sources.list /root/apt-off/sources.list.top
    echo 'deb [trusted=yes] file:/root/debs ./' > /etc/apt/sources.list.d/lamina-local.list
    apt-get update
    avail=""
    for p in $PKGS; do apt-cache show "$p" >/dev/null 2>&1 && avail="$avail $p" || echo "WARN: package $p not available"; done
    apt-get install -y $avail
    rm -f /etc/apt/sources.list.d/lamina-local.list
    [ -e /root/apt-off/sources.list.top ] && mv /root/apt-off/sources.list.top /etc/apt/sources.list
    mv /root/apt-off/* /etc/apt/sources.list.d/ 2>/dev/null || true
    rm -rf /root/apt-off /root/debs
else
    apt-get update
    if ! apt-get install -y $PKGS; then
        for p in $PKGS; do apt-get install -y "$p" || echo "WARN: package $p not installed"; done
    fi
fi
command -v amixer

echo "== the Lamina layer: everything we update (lamina-stream + libs, our scripts, defaults, Lamina Link)"
# One folder per version in /var/lib/lamina/layers; /opt/lamina = the one in use (lamina-layer
# picks it at every boot; lamina-update brings new versions; lamina-guard keeps them only if they work).
LV=$(cat /root/layer/VERSION)
[[ "$LV" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || { echo "FATAL: bad layer version"; exit 1; }
install -d -m 0755 /var/lib/lamina/layers /var/lib/lamina/update
mkdir -p "/var/lib/lamina/layers/$LV"
tar -xJf "/root/layer/layer-$LV.tar.xz" -C "/var/lib/lamina/layers/$LV" --no-same-owner
cp /root/layer/manifest.json "/var/lib/lamina/layers/$LV/"
[ -s /root/layer/manifest.json.sig ] && cp /root/layer/manifest.json.sig "/var/lib/lamina/layers/$LV/"
test "$(cat "/var/lib/lamina/layers/$LV/VERSION")" = "$LV"
chown -R root:root /var/lib/lamina/layers
chmod -R go-w /var/lib/lamina/layers
printf 'GOOD=%s\nTRY=\nTRIES=0\n' "$LV" > /var/lib/lamina/update/state
echo "$(date -u +%FT%TZ) image built with v$LV" > /var/lib/lamina/update/history
# /opt/lamina: a read-only bind mount of the version in use (lamina-layer mounts it at every
# boot; mounted here too while the image is put together, unmounted at the end)
mkdir -p /opt/lamina
mount --bind "/var/lib/lamina/layers/$LV" /opt/lamina
mount -o remount,bind,ro /opt/lamina

echo "== the fixed base: boot guard, our update key, and the paths that point into the layer"
install -d /usr/lib/lamina-base /usr/share/lamina-base
install -m 0755 "$G/base/lamina-layer" "$G/base/lamina-guard" /usr/lib/lamina-base/
install -m 0644 "$G/base/lamina-update.pub.pem" /usr/share/lamina-base/update.pub.pem
install -m 0644 "$G/base/BASE_VERSION" /usr/share/lamina-base/BASE_VERSION
install -m 0644 /root/layer/selftest-1080p60.h264 /usr/share/lamina-base/selftest-1080p60.h264
# the extras this layer lists come with a new image too (Laminas already out there fetch them with
# the update): /var/lib/lamina/extras/<sha256>.raw, where lamina-extras looks; checked against the
# layer's signed list (etc/extras.list) here and again at every start
install -d -m 0755 /var/lib/lamina/extras
while read -r xn xs xz _; do
    [ -n "$xn" ] || continue
    test -f "/root/layer/extras/$xs.raw" || { echo "FATAL: extra $xn is not in the layer package"; exit 1; }
    test "$(sha256sum "/root/layer/extras/$xs.raw" | cut -d' ' -f1)" = "$xs"
    test "$(stat -c %s "/root/layer/extras/$xs.raw")" = "$xz"
    install -m 0644 "/root/layer/extras/$xs.raw" "/var/lib/lamina/extras/$xs.raw"
    echo "extra $xn: $((xz / 1024)) KB"
done < <(cat "/var/lib/lamina/layers/$LV/etc/extras.list" 2>/dev/null)
rm -rf /root/layer
openssl pkey -pubin -in /usr/share/lamina-base/update.pub.pem -noout
/usr/lib/lamina-base/lamina-layer --check "/var/lib/lamina/layers/$LV"
if [ -s "/var/lib/lamina/layers/$LV/manifest.json.sig" ]; then
    openssl pkeyutl -verify -pubin -inkey /usr/share/lamina-base/update.pub.pem -rawin \
        -in "/var/lib/lamina/layers/$LV/manifest.json" -sigfile "/var/lib/lamina/layers/$LV/manifest.json.sig"
else
    echo "WARN: this image's layer is unsigned (no update key in the build)"
fi
[ ! -e /usr/lib/lamina ] || [ -L /usr/lib/lamina ] || { echo "FATAL: /usr/lib/lamina exists"; exit 1; }
ln -sfn /opt/lamina/libexec /usr/lib/lamina
ln -sfn /opt/lamina/share /usr/share/lamina
install -d /usr/local/bin /usr/local/etc /usr/local/share /usr/share/doc
ln -sfn /opt/lamina/local/bin/moonlight /usr/local/bin/moonlight
ln -sfn /opt/lamina/local/bin/lamina-stream /usr/local/bin/lamina-stream
ln -sfn /opt/lamina/local/etc/moonlight.conf /usr/local/etc/moonlight.conf
ln -sfn /opt/lamina/local/share/moonlight /usr/local/share/moonlight
ln -sfn /opt/lamina/doc/lamina-stream /usr/share/doc/lamina-stream
echo /opt/lamina/local/lib > /etc/ld.so.conf.d/lamina-local.conf
ldconfig
install -m 0644 "$G/base/lamina.tmpfiles" /usr/lib/tmpfiles.d/lamina.conf
install -m 0644 "$G/base/lamina-layer.service" "$G/base/lamina-guard.service" "$G/base/lamina-update.service" /etc/systemd/system/
systemctl enable lamina-layer.service lamina-guard.service lamina-update.service

echo "== stream engine: lamina-stream (patched moonlight-embedded, CLI only, no GUI), from the layer"
test -x /usr/local/bin/moonlight
test -L /usr/local/bin/lamina-stream
test -s /usr/share/lamina-base/selftest-1080p60.h264
missing=0
for f in /usr/local/bin/moonlight /usr/local/lib/*.so*; do
    m=$(ldd "$f" 2>&1 | grep 'not found' || true)
    if [ -n "$m" ]; then echo "MISSING ($f): $m"; missing=1; fi
done
[ "$missing" = 0 ] || { echo "FATAL: stream engine runtime libraries missing"; exit 1; }
/usr/local/bin/moonlight help 2>&1 | head -12 || true

echo "== kiosk user + files"
id lamina 2>/dev/null || useradd --create-home --shell /usr/sbin/nologin --comment "StreamOS kiosk" lamina
usermod -aG video,render,input,audio lamina
passwd -l lamina
install -d /etc/lamina
sed -e "s|@HOST@|${LAMINA_HOST}|g" -e "s|@LABEL@|${LAMINA_LABEL}|g" -e "s|@RES@|${LAMINA_RES}|g" \
    -e "s|@FPS@|${LAMINA_FPS}|g" -e "s|@BITRATE@|${LAMINA_BITRATE}|g" "$G/stream.conf.in" > /etc/lamina/stream.conf
chmod 0644 /etc/lamina/stream.conf
cat /etc/lamina/stream.conf
install -m 0644 "$G/lamina-kiosk.service" "$G/lamina-override.service" "$G/lamina-journal.service" /etc/systemd/system/
install -m 0644 "$G/90-lamina.rules" /etc/udev/rules.d/90-lamina.rules
echo lamina > /etc/hostname
sed -i '/^127\.0\.1\.1/d' /etc/hosts; echo '127.0.1.1 lamina' >> /etc/hosts

echo "== our scripts must at least parse"
for f in /usr/lib/lamina/lamina-start /usr/lib/lamina/lamina-link \
         /usr/lib/lamina/lamina-netd /usr/lib/lamina/lamina-update /usr/lib/lamina/lamina-conf.sh \
         /usr/lib/lamina-base/lamina-layer /usr/lib/lamina-base/lamina-guard; do bash -n "$f"; done
test -s /usr/share/lamina/LaminaPixel.ttf
test -s /opt/lamina/etc/defaults.conf

echo "== the seed slot: the delivery PC writes this laptop's Lamina Link key here (never CI)"
# one 4 KiB block: a header line, then zeros; build/inject_seed.py finds it in the raw image
# and fills in "KEY=..." in place; lamina-layer installs it as /etc/lamina/link.key at the first
# boot and empties the slot again.
python3 -c 'import sys; h = b"LAMINA-SEED-SLOT-v1\n"; open(sys.argv[1], "wb").write(h + bytes(4096 - len(h)))' /var/lib/lamina/seed.bin
chmod 0600 /var/lib/lamina/seed.bin
test ! -e /etc/lamina/link.key || { echo "FATAL: a Lamina Link key is in the image"; exit 1; }

echo "== pairing identity: made on first boot of each install, kept across boots, never baked in"
install -d -o lamina -g lamina -m 0700 /var/lib/lamina/client
[ -z "$(ls -A /var/lib/lamina/client)" ] || { echo "FATAL: a client identity is baked into the image"; exit 1; }
rm -rf /home/lamina/.cache/moonlight


echo "== boot straight into the kiosk, no other way in"
systemctl enable lamina-kiosk.service lamina-override.service
systemctl set-default graphical.target
systemctl mask getty@.service serial-getty@.service autovt@.service console-getty.service \
    ctrl-alt-del.target debug-shell.service systemd-firstboot.service
mkdir -p /etc/systemd/logind.conf.d
printf '[Login]\nNAutoVTs=0\nReserveVT=0\n' > /etc/systemd/logind.conf.d/90-lamina.conf
printf 'kernel.sysrq = 0\nkernel.printk = 3 3 3 3\n' > /etc/sysctl.d/90-lamina.conf
# The stream's video socket asks for ~2 MB of receive buffer (a busy key frame arrives as one
# burst of 100+ packets); Linux silently caps it at net.core.rmem_max (208 KB by default) for a
# normal user like the kiosk's, and drops the rest of the burst.
printf 'net.core.rmem_max = 8388608\nnet.core.wmem_max = 8388608\nnet.core.netdev_max_backlog = 5000\n' >> /etc/sysctl.d/90-lamina.conf

echo "== network: NetworkManager (wired DHCP by itself; Wi-Fi through our Wi-Fi screen)"
# Wired NICs (VirtualBox NAT, QEMU user-net, Ethernet, USB tethering) come up by themselves with
# DHCP; the DHCP client id is the NIC's MAC, so copies of this image never share a lease.
mkdir -p /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/90-lamina.conf <<'NMCONF'
[main]
plugins=keyfile

[keyfile]
unmanaged-devices=none

[connection]
# Wi-Fi power saving off: a napping radio adds 50-200 ms spikes
wifi.powersave=2
ipv4.dhcp-client-id=mac

[device]
wifi.scan-rand-mac-address=no
NMCONF
rm -f /etc/systemd/network/90-lamina-dhcp.network
systemctl disable systemd-networkd.service systemd-networkd.socket systemd-networkd-wait-online.service 2>/dev/null || true
systemctl enable NetworkManager.service
systemctl disable NetworkManager-wait-online.service 2>/dev/null || true
command -v nmcli
# The Wi-Fi screen runs as the kiosk user: it may scan, join and save Wi-Fi networks (and
# nothing else NetworkManager guards). Saved networks join by themselves at the next boot.
mkdir -p /etc/polkit-1/rules.d
cat > /etc/polkit-1/rules.d/50-lamina-wifi.rules <<'PKRULE'
// StreamOS: the kiosk user ("lamina") may scan for, join and save Wi-Fi networks.
polkit.addRule(function(action, subject) {
    var wifi = ["org.freedesktop.NetworkManager.network-control",
                "org.freedesktop.NetworkManager.wifi.scan",
                "org.freedesktop.NetworkManager.enable-disable-wifi",
                "org.freedesktop.NetworkManager.settings.modify.own",
                "org.freedesktop.NetworkManager.settings.modify.system"];
    if (subject.user == "lamina" && wifi.indexOf(action.id) >= 0) {
        return polkit.Result.YES;
    }
});
PKRULE
command -v pkcheck >/dev/null && echo "polkit rule for the Wi-Fi screen installed" || echo "WARN: polkitd missing: the Wi-Fi screen cannot join networks"

echo "== Wi-Fi without spikes + DSCP on the tunnel (real laptops only; lamina-netd)"
install -m 0644 "$G/lamina-netd.service" /etc/systemd/system/
systemctl enable lamina-netd.service
install -d -o lamina -g lamina -m 0755 /var/lib/lamina/state   # remembered pacing mode

echo "== sound: ALSA straight to the card (no sound server adding latency)"
systemctl unmask alsa-restore.service alsa-state.service 2>/dev/null || true
ls /usr/share/alsa/cards 2>/dev/null | head -3 || true

echo "== Lamina Link: our own private network (Headscale), in VMs and on real laptops"
# tailscaled/tailscale are our build of tailscale.com 1.104.7 + link/patches (see link/NOTICE):
# the control protocol goes over a WebSocket (Lamina Link's control server sits behind
# Cloudflare, which only passes WebSocket upgrades). They are part of the Lamina layer (updatable);
# the base keeps Tailscale's systemd unit and its defaults file.
# (files one by one: "cp -a dir/. /" would also copy the build runner's owner and mode onto /,
# /etc and /etc/systemd themselves; found by the optimiser)
install -m 0644 /root/ts-root/etc/systemd/system/tailscaled.service /etc/systemd/system/tailscaled.service
install -m 0644 /root/ts-root/etc/default/tailscaled /etc/default/tailscaled
rm -rf /root/ts-root
ln -sfn /opt/lamina/link/tailscaled /usr/sbin/tailscaled
ln -sfn /opt/lamina/link/tailscale /usr/bin/tailscale
test -x /usr/sbin/tailscaled
grep -q '^TS_CONTROL_WEBSOCKET=' /etc/default/tailscaled || echo 'TS_CONTROL_WEBSOCKET=1' >> /etc/default/tailscaled
# never upload logs to Tailscale Inc. Our tailscaled is built without its log uploader
# (build_link.sh checks that); this switches it off as well, in case a build ever has one
sed -i 's/^FLAGS=.*/FLAGS="--no-logs-no-support"/' /etc/default/tailscaled
grep -q '^TS_NO_LOGS_NO_SUPPORT=' /etc/default/tailscaled || echo 'TS_NO_LOGS_NO_SUPPORT=true' >> /etc/default/tailscaled
grep -q '^FLAGS="--no-logs-no-support"' /etc/default/tailscaled
install -m 0644 "$G/lamina-link.service" /etc/systemd/system/
systemctl enable tailscaled.service lamina-link.service
/usr/bin/tailscale version | head -1

echo "== remove what a kiosk must not have"
apt-get purge -y cloud-init openssh-server unattended-upgrades 2>/dev/null || apt-get purge -y cloud-init || true
rm -rf /etc/cloud /var/lib/cloud
systemctl disable apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

echo "== USB sticks on real laptops: UEFI removable path, all storage drivers in the initramfs"
# virt-customize does not mount the EFI system partition: find the FAT partition and mount it
ESP=$(blkid -c /dev/null -t TYPE=vfat -o device 2>/dev/null | head -1 || true)
echo "EFI system partition: ${ESP:-none}"
ESP_MOUNTED=0
if [ -n "$ESP" ] && ! mountpoint -q /boot/efi; then
    mkdir -p /boot/efi && mount "$ESP" /boot/efi && ESP_MOUNTED=1
fi
if [ -d /boot/efi/EFI ]; then
    find /boot/efi -maxdepth 3 | sort
    if [ ! -e /boot/efi/EFI/BOOT/BOOTX64.EFI ] && [ -e /boot/efi/EFI/debian/shimx64.efi ]; then
        mkdir -p /boot/efi/EFI/BOOT
        cp /boot/efi/EFI/debian/shimx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI
    fi
    for f in grubx64.efi mmx64.efi; do
        [ -e /boot/efi/EFI/BOOT/$f ] || [ ! -e /boot/efi/EFI/debian/$f ] || cp /boot/efi/EFI/debian/$f /boot/efi/EFI/BOOT/$f
    done
    # shim's fallback (fbx64.efi) would write a boot entry into the laptop's firmware: never
    rm -f /boot/efi/EFI/BOOT/fbx64.efi
    find /boot/efi -maxdepth 3 | sort
    test -e /boot/efi/EFI/BOOT/BOOTX64.EFI
else
    echo "WARN: no EFI system partition found"
fi
[ "$ESP_MOUNTED" = 1 ] && umount /boot/efi
if ! grep -rqs '^MODULES=most' /etc/initramfs-tools/initramfs.conf /etc/initramfs-tools/conf.d/ \
   || grep -rqs '^MODULES=dep' /etc/initramfs-tools/conf.d/; then
    printf 'MODULES=most\n' > /etc/initramfs-tools/conf.d/90-lamina-usb
    update-initramfs -u -k all
fi

echo "== a small journal kept on disk (the last boots survive a pulled stick; 16 MB at most)"
mkdir -p /etc/systemd/journald.conf.d /var/log/journal
printf '[Journal]\nStorage=persistent\nSystemMaxUse=16M\nSystemMaxFileSize=4M\nRuntimeMaxUse=16M\nSyncIntervalSec=30s\n' > /etc/systemd/journald.conf.d/lamina.conf
echo "== GRUB: no menu, quiet boot, editing locked"
cat > /etc/default/grub.d/90-lamina.cfg <<EOF
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISABLE_RECOVERY=true
GRUB_DISABLE_OS_PROBER=true
GRUB_TERMINAL=console
GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3 systemd.show_status=false rd.udev.log_level=3 vt.global_cursor_default=0 usb-storage.delay_use=0"
GRUB_CMDLINE_LINUX="console=ttyS0,115200 console=tty1 consoleblank=0"
EOF
set +x   # never log the GRUB password or its hash
PW=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
HASH=$(printf '%s\n%s\n' "$PW" "$PW" | grub-mkpasswd-pbkdf2 2>/dev/null | sed -n 's/.* is \(grub\.pbkdf2\..*\)$/\1/p' || true)
unset PW
if [ -n "$HASH" ] && grep -q '^CLASS="--class gnu-linux --class gnu --class os"' /etc/grub.d/10_linux; then
    sed -i 's/^CLASS="--class gnu-linux --class gnu --class os"/CLASS="--class gnu-linux --class gnu --class os --unrestricted"/' /etc/grub.d/10_linux
    printf '#!/bin/sh\ncat <<EOF\nset superusers="lamina"\npassword_pbkdf2 lamina %s\nEOF\n' "$HASH" > /etc/grub.d/01_lamina_lock
    chmod 0755 /etc/grub.d/01_lamina_lock
    echo "GRUB menu editing locked"
fi
unset HASH
set -x
if update-grub; then
    if [ -e /etc/grub.d/01_lamina_lock ] && ! grep -q -- '--unrestricted' /boot/grub/grub.cfg; then
        rm -f /etc/grub.d/01_lamina_lock; update-grub   # never ship a menu that asks for a password
    fi
else
    echo "WARN: update-grub failed, default boot entry kept"
    rm -f /etc/grub.d/01_lamina_lock
fi
grep -E 'linux\s|superusers|unrestricted' /boot/grub/grub.cfg | head -5 || true

echo "== the system's own folders belong to root (earlier images had / owned by the CI runner's user)"
chown root:root / /etc /etc/systemd /etc/systemd/system /etc/default /usr /usr/local /usr/local/bin /usr/local/etc /usr/local/share /var /var/lib /opt
chmod 0755 / /etc /etc/systemd /etc/systemd/system /etc/default /usr /usr/local /usr/local/bin /usr/local/etc /usr/local/share /var /var/lib /opt
for d in / /etc /etc/systemd/system /usr /var/lib /opt; do
    [ "$(stat -c '%u:%g %a' "$d")" = "0:0 755" ] || { echo "FATAL: $d is $(stat -c '%u:%g %a' "$d")"; exit 1; }
done

bash "$G/perf-base.sh"      # lighter base, quicker boot (leftovers, docs, dead firmware, boot order)

echo "== tidy"
umount /opt/lamina
rm -f /etc/machine-id /var/lib/dbus/machine-id; systemd-machine-id-setup
apt-get clean; rm -rf /var/lib/apt/lists/* /root/guest /var/log/*.log /var/log/apt/* /tmp/* /var/tmp/*
df -h / 2>&1 || true
echo "provision done"
