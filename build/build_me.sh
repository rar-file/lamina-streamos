#!/bin/bash
# build_me.sh: build moonlight-embedded (GPL-3.0, pure CLI GameStream client: no GUI, no dialogs)
# from its release tarball inside a debian:trixie container, so the binary matches the image.
# Output: work/me-root/ (an install tree for /usr/local) + work/me-runtime-packages.txt
set -euxo pipefail
cd "$(dirname "$0")/.."
ME_VER=2.7.1
ME_URL=https://github.com/moonlight-stream/moonlight-embedded/releases/download/v$ME_VER/moonlight-embedded-$ME_VER.tar.xz
ME_SHA256=bacbccd15ac01708f35da553eb1bcdccbc887545a6cf2bfcea3e87031dc7276c
mkdir -p dl work
[ -f dl/me.tar.xz ] || curl -fsSL -o dl/me.tar.xz "$ME_URL"
echo "$ME_SHA256  dl/me.tar.xz" | sha256sum -c -
rm -rf work/me-root work/me-src; mkdir -p work/me-root work/me-src
docker run --rm -v "$PWD/dl:/dl:ro" -v "$PWD/work:/work" debian:trixie bash -euxc '
  apt-get update
  apt-get install -y --no-install-recommends build-essential cmake pkg-config xz-utils ca-certificates \
      libopus-dev libexpat1-dev libssl-dev libavahi-client-dev libcurl4-openssl-dev libevdev-dev \
      libudev-dev libavcodec-dev libavutil-dev libsdl2-dev uuid-dev
  tar -C /work/me-src -xf /dl/me.tar.xz --strip-components=1
  cmake -S /work/me-src -B /work/me-src/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
  cmake --build /work/me-src/build -j"$(nproc)"
  DESTDIR=/work/me-root cmake --install /work/me-src/build
  # runtime packages = owners of every shared library the binary + its own libs need
  export LD_LIBRARY_PATH=/work/me-root/usr/local/lib
  for f in /work/me-root/usr/local/bin/moonlight /work/me-root/usr/local/lib/*.so*; do ldd "$f"; done \
    | awk "/=> \//{print \$3}" | sort -u | grep -v /work/ \
    | xargs -r -n1 readlink -f | xargs -r dpkg -S 2>/dev/null | cut -d: -f1 | sort -u > /work/me-runtime-packages.txt
  cat /work/me-runtime-packages.txt
  /work/me-root/usr/local/bin/moonlight help | head -5 || true
  chmod -R a+rX /work/me-root /work/me-runtime-packages.txt
'
find work/me-root -type f | head -30
