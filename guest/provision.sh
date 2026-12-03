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

echo "== packages"
echo 'APT::Install-Recommends "false";' > /etc/apt/apt.conf.d/90lamina-norecommends
echo 'man-db man-db/auto-update boolean false' | debconf-set-selections || true
PKGS=$(grep -E '^[a-z0-9]' "$G/packages.txt" | paste -sd' ')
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

echo "== Moonlight libraries check"
test -x /opt/moonlight/AppRun
cat /opt/moonlight/AppRun
# must-have: the app, the X11 platform plugin, TLS (pairing), EGL integration. Build FAILS if any lib is missing.
missing=0
for f in /opt/moonlight/usr/bin/moonlight /opt/moonlight/usr/plugins/platforms/libqxcb.so \
         /opt/moonlight/usr/plugins/tls/libqopensslbackend.so \
         /opt/moonlight/usr/plugins/xcbglintegrations/libqxcb-egl-integration.so; do
    m=$(LD_LIBRARY_PATH=/opt/moonlight/usr/lib ldd "$f" 2>&1 | grep 'not found' || true)
    if [ -n "$m" ]; then echo "MISSING ($f): $m"; missing=1; fi
done
# nice-to-have plugins: warn only
for f in $(find /opt/moonlight/usr/plugins /opt/moonlight/usr/qml -name '*.so'); do
    LD_LIBRARY_PATH=/opt/moonlight/usr/lib ldd "$f" 2>&1 | grep 'not found' | sed "s|^|WARN missing ($f): |" || true
done
[ "$missing" = 0 ] || { echo "FATAL: Moonlight runtime libraries missing"; exit 1; }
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
rm -f /etc/machine-id /var/lib/dbus/machine-id; systemd-machine-id-setup
apt-get clean; rm -rf /var/lib/apt/lists/* /root/guest /var/log/*.log /var/log/apt/* /tmp/* /var/tmp/*
echo "provision done"
