#!/bin/bash
# fetch_debs.sh: download every .deb the kiosk needs, with its full dependency closure, in a
# clean debian:trixie container on the runner (normal networking), and index them as a local
# apt repository. The image build installs from that repo OFFLINE, so the libguestfs
# appliance needs no network at all.
# Output: dl/debs/*.deb + dl/debs/Packages
set -euxo pipefail
cd "$(dirname "$0")/.."
rm -rf dl/debs; mkdir -p dl/debs
# EXTRA_PACKAGES_FILE: more packages for a test image (e.g. guest/packages-portal-webkitgtk.txt)
cat guest/packages.txt work/me-runtime-packages.txt ${EXTRA_PACKAGES_FILE:-} 2>/dev/null | grep -E '^[a-z0-9]' | sort -u > work/all-packages.txt
docker run --rm -v "$PWD/dl/debs:/out" -v "$PWD/work/all-packages.txt:/packages.txt:ro" debian:trixie bash -euxc '
  # firmware for real laptops (GPU, Ethernet) lives in Debian main archive component non-free-firmware
  sed -i "s/^Components: main$/Components: main non-free-firmware/" /etc/apt/sources.list.d/debian.sources
  apt-get -o Acquire::Retries=3 update
  want=""
  for p in $(cat /packages.txt); do
    if apt-cache show "$p" >/dev/null 2>&1; then want="$want $p"; else echo "WARN: no package $p in trixie"; fi
  done
  closure=$(apt-cache depends --recurse --no-recommends --no-suggests --no-conflicts --no-breaks \
              --no-replaces --no-enhances $want | grep -E "^[a-z0-9]" | sort -u)
  cd /out && { apt-get download $closure || for p in $closure; do apt-get download "$p" || echo "skip $p"; done; }
  chmod a+r /out/*.deb
'
cp work/all-packages.txt dl/debs/packages.txt
(cd dl/debs && apt-ftparchive packages . > Packages)
ls dl/debs/*.deb | wc -l
du -sh dl/debs
