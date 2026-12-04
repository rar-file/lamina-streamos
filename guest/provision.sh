#!/bin/bash
# provision.sh: turns the stock Debian 13 "generic" cloud image into StreamOS.
# Runs INSIDE the image under virt-customize (a chroot: no running systemd, no cloud-init).
# Inputs (env): LAMINA_HOST LAMINA_LABEL LAMINA_RES LAMINA_FPS LAMINA_BITRATE
# Expects: /root/guest (this folder), /root/debs (offline apt repo), /root/me-root (the engine).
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
command -v cage
command -v amixer

echo "== stream engine: lamina-stream (patched moonlight-embedded, CLI only, no GUI)"
cp -a /root/me-root/. /
chown -R root:root /usr/local /usr/share/lamina /usr/share/doc/lamina-stream
rm -rf /root/me-root
echo /usr/local/lib > /etc/ld.so.conf.d/lamina-local.conf
ldconfig
test -x /usr/local/bin/moonlight
test -L /usr/local/bin/lamina-stream
test -s /usr/share/lamina/selftest-1080p60.h264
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
install -d /usr/lib/lamina /usr/share/lamina /etc/lamina
install -m 0755 "$G/lamina-start" "$G/lamina-session" "$G/lamina-splash.py" /usr/lib/lamina/
install -m 0644 "$G"/fonts/*.ttf /usr/share/lamina/
sed -e "s|@HOST@|${LAMINA_HOST}|g" -e "s|@LABEL@|${LAMINA_LABEL}|g" -e "s|@RES@|${LAMINA_RES}|g" \
    -e "s|@FPS@|${LAMINA_FPS}|g" -e "s|@BITRATE@|${LAMINA_BITRATE}|g" "$G/stream.conf.in" > /etc/lamina/stream.conf
chmod 0644 /etc/lamina/stream.conf
cat /etc/lamina/stream.conf
install -m 0644 "$G/lamina-kiosk.service" "$G/lamina-override.service" "$G/lamina-journal.service" /etc/systemd/system/
install -m 0644 "$G/pam.lamina-kiosk" /etc/pam.d/lamina-kiosk
install -m 0644 "$G/90-lamina.rules" /etc/udev/rules.d/90-lamina.rules
echo lamina > /etc/hostname
sed -i '/^127\.0\.1\.1/d' /etc/hosts; echo '127.0.1.1 lamina' >> /etc/hosts

echo "== our scripts must at least parse"
for f in "$G"/lamina-start "$G"/lamina-session "$G"/lamina-link "$G"/lamina-netd; do bash -n "$f"; done
python3 -m py_compile "$G/lamina-splash.py"

echo "== pairing identity: made on first boot of each install, kept across boots, never baked in"
install -d -o lamina -g lamina -m 0700 /var/lib/lamina/client
[ -z "$(ls -A /var/lib/lamina/client)" ] || { echo "FATAL: a client identity is baked into the image"; exit 1; }
rm -rf /home/lamina/.cache/moonlight

echo "== blank cursor theme (no mouse arrow on the status screens; the stream draws the PC's own cursor)"
python3 - <<'PYCUR'
import os, struct
d = "/usr/share/icons/lamina-blank/cursors"
os.makedirs(d, exist_ok=True)
w = h = 24; size = 24
chunk = struct.pack("<9I", 36, 0xFFFD0002, size, 1, w, h, 0, 0, 0) + bytes(w * h * 4)
head = struct.pack("<4s3I", b"Xcur", 16, 0x10000, 1) + struct.pack("<3I", 0xFFFD0002, size, 28)
open(f"{d}/default", "wb").write(head + chunk)
for n in ("left_ptr", "arrow", "top_left_arrow", "text", "xterm", "pointer", "hand1", "hand2", "watch", "wait", "progress", "crosshair"):
    if not os.path.lexists(f"{d}/{n}"):
        os.symlink("default", f"{d}/{n}")
open("/usr/share/icons/lamina-blank/index.theme", "w").write("[Icon Theme]\nName=lamina-blank\n")
PYCUR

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
install -m 0755 "$G/lamina-netd" /usr/lib/lamina/
install -m 0644 "$G/qos.nft" /etc/lamina/qos.nft
install -m 0644 "$G/lamina-netd.service" /etc/systemd/system/
systemctl enable lamina-netd.service
install -d -o lamina -g lamina -m 0755 /var/lib/lamina/state   # remembered pacing mode

echo "== sound: ALSA straight to the card (no sound server adding latency)"
systemctl unmask alsa-restore.service alsa-state.service 2>/dev/null || true
ls /usr/share/alsa/cards 2>/dev/null | head -3 || true

echo "== Lamina Link: our own private network (Headscale), in VMs and on real laptops"
# tailscaled/tailscale are our build of tailscale.com 1.104.7 + link/patches (see link/NOTICE):
# the control protocol goes over a WebSocket (Lamina Link's control server sits behind
# Cloudflare, which only passes WebSocket upgrades).
cp -a /root/ts-root/. /
rm -rf /root/ts-root
chown root:root /usr/sbin/tailscaled /usr/bin/tailscale
chmod 0755 /usr/sbin/tailscaled /usr/bin/tailscale
grep -q '^TS_CONTROL_WEBSOCKET=' /etc/default/tailscaled || echo 'TS_CONTROL_WEBSOCKET=1' >> /etc/default/tailscaled
install -m 0755 "$G/lamina-link" /usr/lib/lamina/
install -m 0644 "$G/lamina-link.service" /etc/systemd/system/
systemctl enable tailscaled.service lamina-link.service
/usr/bin/tailscale version | head -1

echo "== the lid: closed = the PC locks and this laptop sleeps, opened = straight back to the PC"
# lamina-power owns the lid and the suspend: logind would announce the sleep, and NetworkManager
# would take every network down and up again around it (seconds lost on every lid open)
install -m 0755 "$G/lamina-power" "$G/lamina-linecheck" /usr/lib/lamina/
install -m 0644 "$G/lamina-power.service" /etc/systemd/system/
systemctl enable lamina-power.service
printf '[Login]\nHandleLidSwitch=ignore\nHandleLidSwitchExternalPower=ignore\nHandleLidSwitchDocked=ignore\n' \
    > /etc/systemd/logind.conf.d/91-lamina-lid.conf
python3 -m py_compile /usr/lib/lamina/lamina-power /usr/lib/lamina/lamina-linecheck && rm -rf /usr/lib/lamina/__pycache__

echo "== 4G backup: any modem connects by itself (APN from the provider list); Wi-Fi stays preferred"
echo "   (mobile broadband's route metric 700 > Wi-Fi's 600); NetworkManager calls it metered, so"
echo "   lamina-stream keeps the stream under LAMINA_METERED_BITRATE there"
cat > /etc/NetworkManager/system-connections/lamina-4g.nmconnection <<'NM4G'
[connection]
id=Lamina 4G
type=gsm
autoconnect=true
metered=1

[gsm]
auto-config=true

[ipv4]
method=auto
route-metric=700

[ipv6]
method=auto
route-metric=700
NM4G
chmod 0600 /etc/NetworkManager/system-connections/lamina-4g.nmconnection
systemctl enable ModemManager.service 2>/dev/null || true

echo "== hotel/cafe Wi-Fi login pages: found with a plain HTTP probe, shown only when needed in a"
echo "   sandboxed window (its own user and session, no way to Lamina Link or the PC)"
id lamina-portal 2>/dev/null || useradd --system --no-create-home --home-dir /run/lamina-portal --shell /usr/sbin/nologin     --comment "StreamOS Wi-Fi login page" lamina-portal
usermod -aG video,render,input lamina-portal
passwd -l lamina-portal
install -m 0755 "$G/lamina-portal" "$G/lamina-portal-browser" "$G/lamina-portal-window" /usr/lib/lamina/
install -m 0644 "$G/lamina-portal.service" "$G/lamina-portal-kiosk.service" /etc/systemd/system/
systemctl enable lamina-portal.service
install -d /usr/share/fonts/truetype/lamina
install -m 0644 "$G"/fonts/*.ttf /usr/share/fonts/truetype/lamina/
fc-cache -f /usr/share/fonts/truetype/lamina >/dev/null 2>&1 || true
python3 -m py_compile /usr/lib/lamina/lamina-portal /usr/lib/lamina/lamina-portal-browser && rm -rf /usr/lib/lamina/__pycache__
WPE_DIR=""
[ -d "$G/portal-wpe/opt/lamina-portal" ] && WPE_DIR=/opt/lamina-portal            # builds before 4 Dec evening
[ -d "$G/portal-wpe/usr/lib/lamina-portal" ] && WPE_DIR=/usr/lib/lamina-portal    # the lamina-web extra's place
if [ -n "$WPE_DIR" ]; then
    # our minimal WPE WebKit (portal/build_wpe.sh on feat/wpe; a test image: feat.yml puts it here)
    rm -rf "$WPE_DIR" && mkdir -p "$(dirname "$WPE_DIR")" && cp -a "$G/portal-wpe$WPE_DIR" "$WPE_DIR" && chown -R root:root "$WPE_DIR"
    rm -rf "$G/portal-wpe"
    missing=$(for f in "$WPE_DIR"/bin/* "$WPE_DIR"/libexec/wpe-webkit-2.0/* "$WPE_DIR"/lib/*.so*; do
                  ldd "$f" 2>/dev/null; done | grep "not found" | sort -u || true)
    [ -z "$missing" ] || { echo "WPE for the login page: libraries missing: $missing"; exit 1; }
    test -x /usr/bin/bwrap || { echo "WPE for the login page: no /usr/bin/bwrap (WebKit's sandbox)"; exit 1; }
    echo "WPE for the login page: ok, $(du -sm "$WPE_DIR" | cut -f1) MB in $WPE_DIR, every library found"
else
    python3 -c 'import gi; gi.require_version("Gtk", "4.0"); gi.require_version("WebKit", "6.0")' && echo "WebKit for the login page: ok"
fi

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

echo "== GRUB: no menu, quiet boot, editing locked"
cat > /etc/default/grub.d/90-lamina.cfg <<EOF
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISABLE_RECOVERY=true
GRUB_DISABLE_OS_PROBER=true
GRUB_TERMINAL=console
GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3 systemd.show_status=false rd.udev.log_level=3 vt.global_cursor_default=0"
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

echo "== tidy"
rm -f /etc/machine-id /var/lib/dbus/machine-id; systemd-machine-id-setup
apt-get clean; rm -rf /var/lib/apt/lists/* /root/guest /var/log/*.log /var/log/apt/* /tmp/* /var/tmp/*
df -h / 2>&1 || true
echo "provision done"
