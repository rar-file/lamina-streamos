#!/bin/bash
# build.sh: builds the StreamOS v0 disk on an Ubuntu 24.04 runner (KVM).
#   Debian 13 "generic" cloud image (standard kernel: has the vmwgfx/bochs/e1000 drivers that the
#   "genericcloud" kernel lacks) + virt-customize. No cloud-init at first boot: everything is
#   installed here and the image boots straight into the kiosk.
# Inputs (env): LAMINA_HOST LAMINA_LABEL LAMINA_RES LAMINA_FPS LAMINA_BITRATE
#               LAMINA_UPDATE_SIGNING_KEY (secret, optional: signs the Lamina layer's manifest)
# Output: work/lamina.qcow2; work/layer/ (the Lamina layer package, also in work/feed/stable/)
set -euxo pipefail
cd "$(dirname "$0")/.."

[[ "$LAMINA_HOST" =~ ^[A-Za-z0-9.:-]+$ ]]           || { echo "bad host"; exit 1; }
[[ "$LAMINA_LABEL" =~ ^[A-Za-z0-9\ ._-]{0,40}$ ]]   || { echo "bad label"; exit 1; }
[[ "$LAMINA_RES" =~ ^[0-9]{3,4}x[0-9]{3,4}$ ]]      || { echo "bad resolution"; exit 1; }
[[ "$LAMINA_FPS" =~ ^(30|60|90|120|144)$ ]]         || { echo "bad fps (30/60/90/120/144)"; exit 1; }
[[ "$LAMINA_BITRATE" =~ ^[0-9]{3,6}$ ]]             || { echo "bad bitrate"; exit 1; }

DEB_URL=https://cloud.debian.org/images/cloud/trixie/20261130-2678/debian-13-generic-amd64-20261130-2678.qcow2
DEB_SHA512=34df5beb4e112480ee30c205083cc0890ca2b9f27471b15dcf183799c3c5a547ce0b5fa75fcf1447a353ba077a9da1fee2820ef147027a977c57ffc3f8fe7af0
mkdir -p dl work
[ -f dl/debian.qcow2 ] || curl -fsSL -o dl/debian.qcow2 "$DEB_URL"
echo "$DEB_SHA512  dl/debian.qcow2" | sha512sum -c -
# Moonlight engine: moonlight-embedded, built from source for trixie (pure CLI, no GUI).
bash build/build_me.sh

# Lamina Link (guest/lamina-link): the official Tailscale tarball, pinned, for its systemd unit.
TS_VER=1.104.7
TS_SHA256=e56693ff74a64f2591b7e819c280635a100aae1ddfb0ef058fcd052b7cd8d16c
[ -f dl/tailscale.tgz ] || curl -fsSL -o dl/tailscale.tgz "https://pkgs.tailscale.com/stable/tailscale_${TS_VER}_amd64.tgz"
echo "$TS_SHA256  dl/tailscale.tgz" | sha256sum -c -
rm -rf work/ts-root work/ts; mkdir -p work/ts work/ts-root/etc/systemd/system work/ts-root/etc/default
tar -C work/ts -xzf dl/tailscale.tgz
# the daemon + CLI are OUR build (build_link.sh: tailscale.com + link/patches) and go into the
# Lamina layer; the tarball only provides the systemd unit and its defaults file (base)
bash build/build_link.sh
install -m 0644 "work/ts/tailscale_${TS_VER}_amd64/systemd/tailscaled.service" work/ts-root/etc/systemd/system/
install -m 0644 "work/ts/tailscale_${TS_VER}_amd64/systemd/tailscaled.defaults" work/ts-root/etc/default/tailscaled

# The Lamina layer: everything StreamOS updates, as one signed package (work/layer)
LAYER_VERSION=${LAYER_VERSION:-$(cat guest/VERSION)} bash build/build_layer.sh

# All packages are fetched here (normal network) and installed OFFLINE inside the image:
# the libguestfs appliance's network is unreliable on GitHub runners.
bash build/fetch_debs.sh

# Lamina Link pre-auth key (a CI secret; never in the repo, never in a log)
set +x
LINK_ARGS=()
if [ -n "${LAMINA_LINK_AUTHKEY:-}" ]; then
    (umask 077; printf '%s' "$LAMINA_LINK_AUTHKEY" > work/link.key)
    LINK_ARGS=(--upload work/link.key:/etc/lamina/link.key --chmod 0600:/etc/lamina/link.key)
    echo "Lamina Link key: baked in"
else
    echo "Lamina Link key: none (the image uses LAMINA_HOST only)"
fi
set -x

cp dl/debian.qcow2 work/lamina.qcow2
# 4 GiB: room for laptop firmware; the root partition is the last one, so it simply grows.
qemu-img resize work/lamina.qcow2 4G
export LIBGUESTFS_BACKEND=direct
sudo -E virt-customize -a work/lamina.qcow2 --smp 4 --memsize 4096 --no-network \
    --run-command 'growpart /dev/sda 1 && resize2fs /dev/sda1 || echo "WARN: root not grown"' \
    --copy-in guest:/root \
    --copy-in dl/debs:/root \
    --copy-in work/layer:/root \
    --copy-in work/ts-root:/root \
    --run-command "LAMINA_HOST='$LAMINA_HOST' LAMINA_LABEL='$LAMINA_LABEL' LAMINA_RES='$LAMINA_RES' LAMINA_FPS='$LAMINA_FPS' LAMINA_BITRATE='$LAMINA_BITRATE' bash /root/guest/provision.sh" \
    "${LINK_ARGS[@]}" \
    2>&1 | tee work/customize.log
rm -f work/link.key
sudo -E virt-copy-out -a work/lamina.qcow2 /var/lib/lamina/provision.log work/
sudo chmod a+r work/provision.log
grep -q 'provision done' work/provision.log
sudo -E virt-sparsify --in-place work/lamina.qcow2
sudo chown "$(id -u):$(id -g)" work/lamina.qcow2
qemu-img info work/lamina.qcow2
