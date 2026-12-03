#!/bin/bash
# build.sh: builds the StreamOS v0 disk on an Ubuntu 24.04 runner (KVM).
#   Debian 13 "generic" cloud image (standard kernel: has the vmwgfx/bochs/e1000 drivers that the
#   "genericcloud" kernel lacks) + virt-customize. No cloud-init at first boot: everything is
#   installed here and the image boots straight into the kiosk.
# Inputs (env): LAMINA_HOST LAMINA_LABEL LAMINA_RES LAMINA_FPS LAMINA_BITRATE
# Output: work/lamina.qcow2
set -euxo pipefail
cd "$(dirname "$0")/.."

[[ "$LAMINA_HOST" =~ ^[A-Za-z0-9.:-]+$ ]]           || { echo "bad host"; exit 1; }
[[ "$LAMINA_LABEL" =~ ^[A-Za-z0-9\ ._-]{0,40}$ ]]   || { echo "bad label"; exit 1; }
[[ "$LAMINA_RES" =~ ^[0-9]{3,4}x[0-9]{3,4}$ ]]      || { echo "bad resolution"; exit 1; }
[[ "$LAMINA_FPS" =~ ^[0-9]{2,3}$ ]]                 || { echo "bad fps"; exit 1; }
[[ "$LAMINA_BITRATE" =~ ^[0-9]{3,6}$ ]]             || { echo "bad bitrate"; exit 1; }

DEB_URL=https://cloud.debian.org/images/cloud/trixie/20261130-2678/debian-13-generic-amd64-20261130-2678.qcow2
DEB_SHA512=34df5beb4e112480ee30c205083cc0890ca2b9f27471b15dcf183799c3c5a547ce0b5fa75fcf1447a353ba077a9da1fee2820ef147027a977c57ffc3f8fe7af0
ML_URL=https://github.com/moonlight-stream/moonlight-qt/releases/download/v6.2.0/Moonlight-6.2.0-x86_64.AppImage
ML_SHA256=787b0dcbd42ae90620e76fb8d77d7c441ba6473a91c2d7fc3a0fc2466f992437

mkdir -p dl work
[ -f dl/debian.qcow2 ] || curl -fsSL -o dl/debian.qcow2 "$DEB_URL"
echo "$DEB_SHA512  dl/debian.qcow2" | sha512sum -c -
[ -f dl/moonlight.AppImage ] || curl -fsSL -o dl/moonlight.AppImage "$ML_URL"
echo "$ML_SHA256  dl/moonlight.AppImage" | sha256sum -c -

# Unpack the AppImage's squashfs without running it (offset = end of the ELF runtime).
OFF=$(python3 -c 'import struct,sys; d=open(sys.argv[1],"rb").read(64); o=struct.unpack_from("<Q",d,0x28)[0]; e,n=struct.unpack_from("<HH",d,0x3A); print(o+e*n)' dl/moonlight.AppImage)
rm -rf work/moonlight
unsquashfs -q -n -o "$OFF" -d work/moonlight dl/moonlight.AppImage
ls -la work/moonlight | head

# All packages are fetched here (normal network) and installed OFFLINE inside the image:
# the libguestfs appliance's network is unreliable on GitHub runners.
bash build/fetch_debs.sh

cp dl/debian.qcow2 work/lamina.qcow2
export LIBGUESTFS_BACKEND=direct
sudo -E virt-customize -a work/lamina.qcow2 --smp 4 --memsize 4096 --no-network \
    --copy-in guest:/root \
    --copy-in dl/debs:/root \
    --copy-in work/moonlight:/opt \
    --run-command "LAMINA_HOST='$LAMINA_HOST' LAMINA_LABEL='$LAMINA_LABEL' LAMINA_RES='$LAMINA_RES' LAMINA_FPS='$LAMINA_FPS' LAMINA_BITRATE='$LAMINA_BITRATE' bash /root/guest/provision.sh" \
    2>&1 | tee work/customize.log
sudo -E virt-copy-out -a work/lamina.qcow2 /var/lib/lamina/provision.log work/
sudo chmod a+r work/provision.log
grep -q 'provision done' work/provision.log
sudo -E virt-sparsify --in-place work/lamina.qcow2
sudo chown "$(id -u):$(id -g)" work/lamina.qcow2
qemu-img info work/lamina.qcow2
