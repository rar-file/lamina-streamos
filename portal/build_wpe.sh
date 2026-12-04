#!/bin/bash
# build_wpe.sh: the hotel/cafe login page's browser: our own minimal WPE WebKit + lamina-portal-wpe,
# built in a debian:trixie container for this machine's architecture (amd64 or arm64), installed
# under /opt/lamina-portal. Only what a login page needs: HTML, CSS, JavaScript, forms, cookies,
# TLS. Left out: video/audio (GStreamer), WebRTC, WebGL/WebXR, speech synthesis (flite), AVIF,
# JPEG XL, colour management, WOFF2, XSLT, PDF.js, spell checking, accessibility (ATK), gamepads,
# WebDriver, the remote inspector, the GPU process, the Wayland/headless/legacy (libwpe) platforms,
# docs, introspection. (JavaScriptCore is left as WebKit builds it: turning off its top JIT tier or
# WebAssembly does not compile in 2.54.)
#
# Output: work/wpe/lamina-portal-wpe-<arch>.tar.xz (the /opt/lamina-portal tree), work/wpe/size.txt
#         (its size, and the Debian packages it needs that the base does not have, with their size)
# Pinned: WPE WebKit $WPE_VER (SHA-256 below). A security release = new version + hash here, then
# run the "wpe" workflow (docs/portal-browser.md).
set -euo pipefail
cd "$(dirname "$0")/.."
WPE_VER=${WPE_VER:-2.54.4}
WPE_SHA256=${WPE_SHA256:-1c26f099933666c14a87424907a67b0cb08263e8ea7c7065af644817c05051f7}
mkdir -p dl work/wpe
[ -f "dl/wpewebkit-$WPE_VER.tar.xz" ] || curl -fsSL --retry 3 -o "dl/wpewebkit-$WPE_VER.tar.xz" "https://wpewebkit.org/releases/wpewebkit-$WPE_VER.tar.xz"
echo "$WPE_SHA256  dl/wpewebkit-$WPE_VER.tar.xz" | sha256sum -c -
CCACHE=${CCACHE_DIR:-$PWD/dl/ccache}
mkdir -p "$CCACHE"
docker run --rm -e WPE_VER="$WPE_VER" -e JOBS="${JOBS:-$(nproc)}" -v "$PWD:/repo" -v "$CCACHE:/ccache" -w /repo debian:trixie bash -euxo pipefail -c '
  apt-get -o Acquire::Retries=3 update -qq
  apt-get install -y -qq --no-install-recommends build-essential cmake ninja-build ccache gperf ruby perl python3 unifdef \
    pkg-config xz-utils ca-certificates file libglib2.0-dev libsoup-3.0-dev libicu-dev libharfbuzz-dev libfreetype-dev \
    libfontconfig-dev libjpeg62-turbo-dev libpng-dev libwebp-dev libxml2-dev libsqlite3-dev libepoxy-dev libgbm-dev \
    libdrm-dev libegl-dev libgles-dev libinput-dev libudev-dev libxkbcommon-dev libseccomp-dev libgcrypt20-dev \
    libtasn1-6-dev libatomic1 bubblewrap xdg-dbus-proxy >/dev/null
  export CCACHE_DIR=/ccache CCACHE_MAXSIZE=4G
  mkdir -p /src && tar -C /src -xJf dl/wpewebkit-$WPE_VER.tar.xz
  cd /src/wpewebkit-$WPE_VER
  cmake -S . -B build -GNinja -DPORT=WPE -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_INSTALL_PREFIX=/opt/lamina-portal \
    -DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache \
    -DCMAKE_C_FLAGS="-ffunction-sections -fdata-sections" -DCMAKE_CXX_FLAGS="-ffunction-sections -fdata-sections" \
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,--gc-sections -Wl,-O1" -DCMAKE_EXE_LINKER_FLAGS="-Wl,--gc-sections" \
    -DENABLE_VIDEO=OFF -DENABLE_WEB_AUDIO=OFF -DUSE_GSTREAMER=OFF -DENABLE_MEDIA_STREAM=OFF -DENABLE_MEDIA_RECORDER=OFF \
    -DENABLE_WEB_CODECS=OFF -DENABLE_ENCRYPTED_MEDIA=OFF -DENABLE_WEB_RTC=OFF \
    -DENABLE_SPEECH_SYNTHESIS=OFF -DUSE_FLITE=OFF \
    -DUSE_AVIF=OFF -DUSE_JPEGXL=OFF -DUSE_LCMS=OFF -DUSE_WOFF2=OFF -DUSE_SKIA_OPENTYPE_SVG=OFF -DUSE_LIBHYPHEN=OFF \
    -DENABLE_XSLT=OFF -DENABLE_PDFJS=OFF -DENABLE_SPELLCHECK=OFF -DUSE_ATK=OFF -DENABLE_GAMEPAD=OFF \
    -DENABLE_WEBDRIVER=OFF -DENABLE_DOCUMENTATION=OFF -DENABLE_INTROSPECTION=OFF -DENABLE_JOURNALD_LOG=OFF \
    -DUSE_LIBBACKTRACE=OFF -DUSE_SYSPROF_CAPTURE=OFF \
    -DENABLE_WPE_PLATFORM=ON -DENABLE_WPE_PLATFORM_DRM=ON -DENABLE_WPE_PLATFORM_HEADLESS=OFF \
    -DENABLE_WPE_PLATFORM_WAYLAND=OFF -DENABLE_WPE_LEGACY_API=OFF -DENABLE_WPE_QT_API=OFF \
    -DENABLE_BUBBLEWRAP_SANDBOX=ON -DENABLE_REMOTE_INSPECTOR=OFF -DENABLE_GPU_PROCESS=OFF
  cmake --build build -j"$JOBS"
  DESTDIR=/out cmake --install build --strip
  # the launcher, against what was just installed under /out: copies of its .pc files pointed at
  # /out/opt/lamina-portal (a pkg-config sysroot would move the system ones, glib, too); then the
  # headers and .pc files go
  mkdir -p /tmp/pc
  for f in /out/opt/lamina-portal/lib/pkgconfig/*.pc; do
    sed "s|/opt/lamina-portal|/out/opt/lamina-portal|g" "$f" > "/tmp/pc/$(basename "$f")"
  done
  export PKG_CONFIG_PATH=/tmp/pc
  pkg-config --list-all | grep -i wpe
  mkdir -p /out/opt/lamina-portal/bin
  gcc -Os -o /out/opt/lamina-portal/bin/lamina-portal-wpe /repo/portal/lamina-portal-wpe.c \
    $(pkg-config --cflags --libs wpe-webkit-2.0 wpe-platform-2.0 wpe-platform-drm-2.0) -Wl,-rpath,/opt/lamina-portal/lib
  strip /out/opt/lamina-portal/bin/lamina-portal-wpe
  rm -rf /out/opt/lamina-portal/include /out/opt/lamina-portal/lib/pkgconfig /out/opt/lamina-portal/share/doc
  # the size, honestly: the tree + the Debian packages it needs that the base image does not have
  cd /out/opt/lamina-portal
  du -sh . ; du -ah . | sort -h | tail -15
  for f in $(find . -type f -perm -u+x) $(find . -name "*.so*" -type f); do ldd "$f" 2>/dev/null; done \
    | awk "/=> \//{print \$3}" | sort -u | grep -v /opt/lamina-portal | xargs -r readlink -f | xargs -r dpkg -S 2>/dev/null \
    | cut -d: -f1 | sort -u > /repo/work/wpe/runtime-packages.txt
  { echo "tree: $(du -sk . | cut -f1) KB"; echo "runtime packages:"; for p in $(cat /repo/work/wpe/runtime-packages.txt); do
      echo "  $p $(dpkg-query -W -f "\${Installed-Size}" "$p") KB"; done; } > /repo/work/wpe/size.txt
  cat /repo/work/wpe/size.txt
  tar -C /out -cJf /repo/work/wpe/lamina-portal-wpe-$(dpkg --print-architecture).tar.xz opt/lamina-portal
  chmod -R a+rwX /repo/work/wpe /ccache
'
ls -la work/wpe
