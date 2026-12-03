#!/bin/bash
# provision.sh: turns the stock Debian 13 "generic" cloud image into StreamOS v0.
# Runs INSIDE the image under virt-customize (a chroot: no running systemd, no cloud-init).
# Inputs (env): LAMINA_HOST LAMINA_LABEL LAMINA_RES LAMINA_FPS LAMINA_BITRATE
# Expects: /root/guest (this folder) and /opt/moonlight (the extracted Moonlight AppImage).
set -euxo pipefail
mkdir -p /var/lib/lamina
exec > >(tee /var/lib/lamina/provision.log) 2>&1
G=/root/guest
export DEBIAN_FRONTEND=noninteractive

echo "== image facts"
cat /etc/debian_version
dpkg -l | grep -E 'netplan|ifupdown|systemd-networkd|systemd-resolved|network-manager|cloud-init|grub-(pc|efi)|linux-image' || true
ls -la /etc/netplan /etc/network /etc/systemd/network /etc/default/grub.d 2>&1 || true

echo "== DNS for the build (the image points at systemd-resolved, which is not running here)"
if [ -e /etc/resolv.conf ] || [ -L /etc/resolv.conf ]; then mv /etc/resolv.conf /etc/resolv.conf.lamina-orig; fi
# libguestfs' appliance network is 169.254.0.0/16 with its DNS at 169.254.2.3 (QEMU user-net)
printf 'nameserver 169.254.2.3
nameserver 10.0.2.3
nameserver 8.8.8.8
options timeout:2 attempts:1
' > /etc/resolv.conf
ip -4 addr 2>/dev/null || true; ip route 2>/dev/null || true; grep '^hosts' /etc/nsswitch.conf || true
getent hosts deb.debian.org || echo "WARN: DNS still failing"

echo "== packages"
echo 'APT::Install-Recommends "false";' > /etc/apt/apt.conf.d/90lamina-norecommends
echo 'man-db man-db/auto-update boolean false' | debconf-set-selections || true
apt-get update
PKGS="cage xwayland wlr-randr python3-pil curl ca-certificates
 libegl1 libgl1 libgles2 libegl-mesa0 libgl1-mesa-dri libglx-mesa0 libgbm1
 libwayland-client0 libwayland-cursor0 libwayland-egl1 libxkbcommon0 libxkbcommon-x11-0
 fontconfig fonts-dejavu-core libfreetype6 libfontconfig1 libasound2t64 libpulse0
 libva2 libva-drm2 libva-x11-2 libvdpau1 libdrm2
 libx11-6 libx11-xcb1 libxcb1 libxcb-cursor0 libxrandr2 libxi6 libxcursor1 libxss1 libxtst6 libsm6 libice6
 libdbus-1-3 libglib2.0-0t64 libgssapi-krb5-2"
if ! apt-get install -y $PKGS; then
    for p in $PKGS; do apt-get install -y "$p" || echo "WARN: package $p not installed"; done
fi
command -v cage

echo "== Moonlight libraries check"
test -x /opt/moonlight/AppRun
for f in /opt/moonlight/usr/bin/moonlight /opt/moonlight/usr/plugins/platforms/libqxcb.so; do
    LD_LIBRARY_PATH=/opt/moonlight/usr/lib ldd "$f" | grep 'not found' | sed "s|^|MISSING ($f): |" || true
done
timeout 20 /opt/moonlight/AppRun --help 2>&1 | head -40 || true

echo "== kiosk user + files"
id lamina 2>/dev/null || useradd --create-home --shell /usr/sbin/nologin --comment "StreamOS kiosk" lamina
usermod -aG video,render,input,audio lamina
passwd -l lamina
install -d /usr/lib/lamina /usr/share/lamina /etc/lamina
install -m 0755 "$G/lamina-session" "$G/lamina-splash.py" /usr/lib/lamina/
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

echo "== boot straight into the kiosk, no other way in"
systemctl enable lamina-kiosk.service lamina-override.service
systemctl set-default graphical.target
systemctl mask getty@.service serial-getty@.service autovt@.service console-getty.service \
    ctrl-alt-del.target debug-shell.service systemd-firstboot.service
mkdir -p /etc/systemd/logind.conf.d
printf '[Login]\nNAutoVTs=0\nReserveVT=0\n' > /etc/systemd/logind.conf.d/90-lamina.conf
printf 'kernel.sysrq = 0\nkernel.printk = 3 3 3 3\n' > /etc/sysctl.d/90-lamina.conf

echo "== network: DHCP on any wired NIC (VirtualBox NAT / QEMU user-net)"
mkdir -p /etc/systemd/network
printf '[Match]\nType=ether\n\n[Network]\nDHCP=yes\n' > /etc/systemd/network/90-lamina-dhcp.network
[ -x /usr/lib/systemd/systemd-networkd ] || [ -x /lib/systemd/systemd-networkd ] || apt-get install -y systemd-networkd || true
systemctl enable systemd-networkd.service
systemctl disable systemd-networkd-wait-online.service 2>/dev/null || true

echo "== remove what a kiosk must not have"
apt-get purge -y cloud-init openssh-server unattended-upgrades 2>/dev/null || apt-get purge -y cloud-init || true
rm -rf /etc/cloud /var/lib/cloud
systemctl disable apt-daily.timer apt-daily-upgrade.timer 2>/dev/null || true

echo "== GRUB: no menu, quiet boot, editing locked"
cat > /etc/default/grub.d/90-lamina.cfg <<EOF
GRUB_TIMEOUT=0
GRUB_TIMEOUT_STYLE=hidden
GRUB_RECORDFAIL_TIMEOUT=0
GRUB_DISABLE_RECOVERY=true
GRUB_DISABLE_OS_PROBER=true
GRUB_TERMINAL=console
GRUB_CMDLINE_LINUX_DEFAULT="quiet loglevel=3 systemd.show_status=false rd.udev.log_level=3 vt.global_cursor_default=0"
GRUB_CMDLINE_LINUX="console=ttyS0,115200 console=tty1 consoleblank=0 video=${LAMINA_RES}"
EOF
set +x   # never log the GRUB password
PW=$(head -c 32 /dev/urandom | base64 | tr -d '\n')
HASH=$(printf '%s\n%s\n' "$PW" "$PW" | grub-mkpasswd-pbkdf2 2>/dev/null | sed -n 's/.* is \(grub\.pbkdf2\..*\)$/\1/p' || true)
unset PW
set -x
if [ -n "$HASH" ] && grep -q '^CLASS="--class gnu-linux --class gnu --class os"' /etc/grub.d/10_linux; then
    sed -i 's/^CLASS="--class gnu-linux --class gnu --class os"/CLASS="--class gnu-linux --class gnu --class os --unrestricted"/' /etc/grub.d/10_linux
    printf '#!/bin/sh\ncat <<EOF\nset superusers="lamina"\npassword_pbkdf2 lamina %s\nEOF\n' "$HASH" > /etc/grub.d/01_lamina_lock
    chmod 0755 /etc/grub.d/01_lamina_lock
fi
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
rm -f /etc/resolv.conf
if [ -e /etc/resolv.conf.lamina-orig ] || [ -L /etc/resolv.conf.lamina-orig ]; then mv /etc/resolv.conf.lamina-orig /etc/resolv.conf; fi
rm -f /etc/machine-id /var/lib/dbus/machine-id; systemd-machine-id-setup
apt-get clean; rm -rf /var/lib/apt/lists/* /root/guest /var/log/*.log /var/log/apt/* /tmp/* /var/tmp/*
echo "provision done"
