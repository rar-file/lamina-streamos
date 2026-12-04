#!/bin/bash
# perf-base.sh: makes the fixed base lighter and quicker to boot. Run by provision.sh (inside the
# image under virt-customize) after everything is installed, just before its tidy step.
# Every cut here is something StreamOS never runs or the kernel can never load; each is measured
# (build/perf_probe.sh, perf-measure.yml). Nothing here changes what is on screen.
set -euxo pipefail
ARCH=$(dpkg --print-architecture)

echo "== perf: / belongs to root again"
# provision.sh installs trees with "cp -a <dir>/. /", which also copies <dir>'s owner and mode onto
# / itself: / ended up owned by the build runner's uid (1001). systemd distrusts paths under a
# non-root-owned / ("unsafe path transition"), and a future uid 1001 would own the root.
stat -c '/ was %U:%G (%u:%g) mode %a' /
chown root:root /
chmod 0755 /

echo "== perf: leftovers of the Debian cloud image a kiosk never runs"
# Exact list (no autoremove: apt would also take auto-installed packages we need, e.g. python3).
# cloud-initramfs-growroot grew the root partition to the whole disk at every boot (growpart in the
# initramfs); the 4 GiB root has ~3 GB free after this, so it stays as built (and so does the fs).
# apt is asked first what it would remove; anything outside this list stops the build.
apt-mark manual python3 iproute2 procps kmod dbus >/dev/null
SLIM="apt-listchanges apt-utils bash-completion bind9-host bind9-libs bsdextrautils cloud-image-utils
 cloud-utils distro-info-data eject ethtool file genisoimage groff-base iptables less libaio1t64 libc-l10n
 libcbor0.10 libfido2-1 libfstrm0 libgdbm6t64 libgpm2 libip4tc2 libip6tc2 libjemalloc2 libjson-c5 liblmdb0
 libmagic-mgc libmagic1t64 libmaxminddb0 libnetfilter-conntrack3 libnetplan1 libnfnetlink0 libnuma1
 libpcap0.8t64 libpci3 libpipeline1 libpopt0 libprotobuf-c1 libsodium23 libuchardet0 liburcu8t64 liburing2
 libuv1t64 libwrap0 libwtmpdb0 libyaml-0-2 locales lsb-release man-db manpages nano netplan-generator
 netplan.io openssh-client openssh-sftp-server pci.ids pciutils psmisc python-apt-common python3-apt
 python3-attr python3-bcrypt python3-blinker python3-certifi python3-cffi-backend python3-chardet
 python3-charset-normalizer python3-configobj python3-cryptography python3-dbus python3-debconf python3-debian
 python3-debianbts python3-distro python3-distro-info python3-idna python3-jinja2 python3-json-pointer
 python3-jsonpatch python3-jsonschema python3-jsonschema-specifications python3-jwt python3-markupsafe
 python3-netplan python3-oauthlib python3-referencing python3-reportbug python3-requests python3-rpds-py
 python3-urllib3 python3-yaml qemu-utils reportbug runit-helper screen socat ssh-import-id sudo tcpdump
 traceroute vim vim-common vim-runtime vim-tiny wget whiptail
 cloud-initramfs-growroot gdisk"
installed=""
for p in $SLIM; do dpkg-query -W -f '${Status}' "$p" 2>/dev/null | grep -q 'ok installed' && installed="$installed $p"; done
if [ -n "$installed" ]; then
    plan=$(apt-get -s purge $installed | awk '/^Purg /{print $2}')
    extra=$(comm -13 <(printf '%s\n' $installed | sort -u) <(printf '%s\n' $plan | sort -u))
    [ -z "$extra" ] || { echo "FATAL: purging the leftovers would also remove: $extra"; exit 1; }
    before=$(du -sm /usr | cut -f1)
    # sudo refuses to go unless told (the kiosk has no admin login: root is locked, no shell)
    SUDO_FORCE_REMOVE=yes DEBIAN_FRONTEND=noninteractive apt-get purge -y $installed
    echo "perf: purged $(echo $installed | wc -w) packages, /usr $before MB -> $(du -sm /usr | cut -f1) MB"
fi
for c in python3 curl nmcli iw nft amixer openssl flock logger tar xz sha256sum systemd-detect-virt; do
    command -v "$c" >/dev/null || { echo "FATAL: $c is gone"; exit 1; }
done

echo "== perf: no docs, man pages or translations (every copyright file and our notices stay)"
cat > /etc/dpkg/dpkg.cfg.d/90-lamina-slim <<'EOF'
# StreamOS: a kiosk has no one to read these (copyright files always stay)
path-exclude=/usr/share/doc/*
path-include=/usr/share/doc/*/copyright
path-exclude=/usr/share/man/*
path-exclude=/usr/share/info/*
path-exclude=/usr/share/locale/*
path-include=/usr/share/locale/locale.alias
path-exclude=/usr/share/lintian/*
EOF
before=$(du -sm /usr/share | cut -f1)
# /usr/share/doc/lamina-* (our GPL licence, notice and patches; FFmpeg's LGPL) is never touched
find /usr/share/doc -mindepth 2 -path '/usr/share/doc/lamina-*' -prune -o ! -type d ! -name copyright -print0 | xargs -0 -r rm -f
find /usr/share/doc -mindepth 1 -type d -empty -delete
rm -rf /usr/share/man/* /usr/share/info/* /usr/share/lintian/*
find /usr/share/locale -mindepth 1 -maxdepth 1 ! -name locale.alias -exec rm -rf {} +
test -s /usr/share/doc/lamina-stream/LICENSE
echo "perf: /usr/share $before MB -> $(du -sm /usr/share | cut -f1) MB"

echo "== perf: firmware this kernel can never load"
before=$(du -sm /usr/lib/firmware | cut -f1)
# iwlwifi tries its newest API first and walks down: per chip family keep the newest file this
# kernel can load, drop newer ones (it never asks for them) and older ones (never reached)
for ko in /usr/lib/modules/*/kernel/drivers/net/wireless/intel/iwlwifi/iwlwifi.ko*; do
    [ -e "$ko" ] || continue
    modinfo -F firmware "$ko" | sed -n 's/^\(iwlwifi-.*\)-\([0-9]\+\)\.ucode$/\1 \2/p'
done | sort -k1,1 -k2,2nr | awk '!seen[$1]++' > /tmp/iwl-max
while read -r fam max; do
    best=$(ls /usr/lib/firmware/ 2>/dev/null | sed -n "s/^$fam-\([0-9]\+\)\.ucode\(\.zst\|\.xz\)\?\$/\1/p" | awk -v m="$max" '$1 <= m' | sort -n | tail -1)
    if [ -z "$best" ]; then continue; fi
    for f in /usr/lib/firmware/"$fam"-*.ucode*; do
        v=$(basename "$f" | sed -n "s/^$fam-\([0-9]\+\)\.ucode.*/\1/p")
        if [ -n "$v" ] && [ "$v" != "$best" ]; then rm -f "$f"; echo "perf: firmware $(basename "$f") (kernel loads $fam-$best)"; fi
    done
done < /tmp/iwl-max
rm -f /tmp/iwl-max
if [ "$ARCH" = amd64 ]; then
    # radios built into ARM SoCs and router chips (no PC has them), the NPU (no driver in this
    # kernel), and MIPI-camera firmware (StreamOS uses only a USB camera, which needs none)
    cd /usr/lib/firmware
    rm -rf ath11k/WCN6750 ath11k/IPQ8074 ath11k/IPQ6018 ath11k/IPQ5018 ath10k/WCN3990 ath10k/QCA4019 \
           mediatek/mt7986_* mediatek/mt7981_* mediatek/mt7988 mediatek/mt8173 mediatek/mt7622_* \
           amdnpu intel/vsc intel/ipu
    cd /
    for d in ath11k/WCN6750 ath11k/IPQ8074 ath11k/IPQ6018 ath11k/IPQ5018 ath10k/WCN3990 ath10k/QCA4019 \
             mediatek/mt7986_ mediatek/mt7981_ mediatek/mt7988 mediatek/mt8173 mediatek/mt7622_ amdnpu intel/vsc intel/ipu; do
        echo "path-exclude=/usr/lib/firmware/$d*"
    done >> /etc/dpkg/dpkg.cfg.d/90-lamina-slim
fi
echo "perf: firmware $before MB -> $(du -sm /usr/lib/firmware | cut -f1) MB"

echo "== perf: an initramfs with only what can find and mount our root (USB stick, SATA, NVMe, VMs)"
# MODULES=most also packs every network card (for NFS root), InfiniBand, datacenter storage
# adapters and filesystems our root never is: 26 MB of modules the boot loader must read from a
# (slow) USB stick at every boot. This hook drops those classes after initramfs-tools has picked
# its modules (and before depmod); every storage, USB, MMC, NVMe and VM disk driver stays.
cat > /etc/initramfs-tools/hooks/zz-lamina-slim <<'HOOK'
#!/bin/sh
PREREQ=""
prereqs() { echo "$PREREQ"; }
case "$1" in prereqs) prereqs; exit 0 ;; esac
for K in "$DESTDIR/usr/lib/modules/$version/kernel" "$DESTDIR/lib/modules/$version/kernel"; do
    [ -d "$K" ] || continue
    cd "$K" || continue
    rm -rf drivers/net drivers/infiniband drivers/firewire drivers/watchdog sound net/sunrpc net/ceph \
        fs/btrfs fs/xfs fs/nfs fs/nfs_common fs/lockd fs/netfs fs/f2fs fs/reiserfs fs/jfs fs/ceph fs/ocfs2 \
        fs/gfs2 fs/nilfs2 fs/udf fs/smb fs/9p fs/afs fs/orangefs \
        drivers/scsi/lpfc drivers/scsi/qla2xxx drivers/scsi/qla4xxx drivers/scsi/bfa drivers/scsi/csiostor \
        drivers/scsi/cxgbi drivers/scsi/qedf drivers/scsi/qedi drivers/scsi/fnic drivers/scsi/libfc \
        drivers/scsi/fcoe drivers/scsi/bnx2fc drivers/scsi/bnx2i drivers/scsi/be2iscsi drivers/scsi/snic \
        drivers/scsi/mpt3sas drivers/scsi/mpi3mr drivers/scsi/megaraid drivers/scsi/aacraid \
        drivers/scsi/smartpqi drivers/scsi/pm8001 drivers/scsi/isci drivers/scsi/mvsas drivers/scsi/aic7xxx \
        drivers/scsi/aic94xx drivers/scsi/esas2r drivers/scsi/sym53c8xx_2 drivers/scsi/pcmcia
    rm -f drivers/scsi/hpsa.ko* drivers/scsi/ipr.ko* drivers/scsi/scsi_debug.ko*
done
rm -rf "$DESTDIR/usr/lib/firmware/rtl_nic" "$DESTDIR/usr/lib/firmware/bnx2" "$DESTDIR/usr/lib/firmware/bnx2x" \
       "$DESTDIR/usr/lib/firmware/qed" "$DESTDIR/usr/lib/firmware/cxgb4" "$DESTDIR/usr/lib/firmware/mellanox"
exit 0
HOOK
chmod 0755 /etc/initramfs-tools/hooks/zz-lamina-slim
before=$(stat -c %s /boot/initrd.img-* | head -1)
update-initramfs -u -k all
echo "perf: initramfs $before -> $(stat -c %s /boot/initrd.img-* | head -1) bytes"
for k in /boot/initrd.img-*; do
    list=$(lsinitramfs "$k")
    for m in ext4 jbd2 virtio_blk virtio_scsi ahci libahci sd_mod nvme usb-storage uas xhci-pci ehci-pci mmc_block sdhci-pci vmw_pvscsi; do
        grep -q "/$m\.ko" <<< "$list" || { echo "FATAL: $m is not in $k"; exit 1; }   # no pipe (pipefail + grep -q)
    done
done

echo "== perf: nothing in the background after boot, nothing extra before the first screen"
# timers that fire soon after boot on a laptop that is often off (man-db alone is seconds of CPU)
for u in man-db.timer apt-listchanges.timer dpkg-db-backup.timer e2scrub_all.timer e2scrub_reap.service \
         fstrim.timer uuidd.socket grub-common.service; do
    systemctl disable "$u" 2>/dev/null || true
done
# binfmt_misc: only Debian's python3.13 registers itself there (running .pyc files directly, which
# nothing here does), and systemd-binfmt took 0.9-1.2 s at every boot (mounting binfmt_misc first)
systemctl mask systemd-binfmt.service proc-sys-fs-binfmt_misc.automount proc-sys-fs-binfmt_misc.mount
# the EFI system partition is only needed to update the boot loader: mount it on first use
# instead of making every boot wait for it (local-fs.target waited 0.9 s for it in CI)
if grep -qE '^[^#]\S*\s+/boot/efi\s+vfat\s' /etc/fstab; then
    sed -i -E 's|^([^#]\S*\s+/boot/efi\s+vfat\s+)(\S+)|\1\2,noauto,x-systemd.automount,x-systemd.idle-timeout=30|' /etc/fstab
    grep /boot/efi /etc/fstab
fi
# the root partition is no longer grown (see above): no growfs check at every boot either
sed -i -E 's/,x-systemd\.growfs//; s/x-systemd\.growfs,//' /etc/fstab
grep -E '\s/\s' /etc/fstab
# user sessions (the kiosk's) need not wait for the network: no remote logins or network homes here
# (Debian's unit orders it after network.target, i.e. after NetworkManager has started)
U=/usr/lib/systemd/system/systemd-user-sessions.service
if [ -r "$U" ] && grep -q '^After=.*network.target' "$U"; then
    sed -e 's/^\(After=.*\) network\.target/\1/' -e 's/^After=network\.target \(.*\)/After=\1/' "$U" > /etc/systemd/system/systemd-user-sessions.service
    if grep -q network.target /etc/systemd/system/systemd-user-sessions.service; then echo "FATAL: user-sessions override"; exit 1; fi
    grep '^After=' /etc/systemd/system/systemd-user-sessions.service
fi
# AppArmor stays as it is; its ~100 profiles are compiled here, once, for the image's kernel (its
# feature set, captured from 6.12.118: guest/apparmor-kernel-features), so no boot compiles them:
# apparmor.service took 0.66 s on CI's every (first) boot, a cached load is ~10x quicker. After the
# purges above, which remove some profiles. Another kernel's features give another cache folder,
# and that boot simply compiles as before.
if [ -x /usr/sbin/apparmor_parser ] && [ -r "$(dirname "$0")/apparmor-kernel-features" ]; then
    rm -rf /var/cache/apparmor/*
    apparmor_parser --write-cache --skip-kernel-load --quiet \
        --kernel-features "$(dirname "$0")/apparmor-kernel-features" -- /etc/apparmor.d ||
        echo "WARN: AppArmor cache not precompiled (the first boot compiles it)"
    for d in /var/cache/apparmor/*/; do echo "perf: AppArmor cache $d: $(ls "$d" | wc -l) profiles"; done
fi
# first boot does not redo what the build already did (ldconfig, hwdb, journal catalog: 0.3+ s)
ldconfig
/usr/lib/systemd/systemd-update-done || echo "WARN: systemd-update-done failed (first boot redoes ldconfig/hwdb)"
ls -la --time-style=full-iso /usr /etc/.updated /var/.updated || true
echo "perf-base done"
