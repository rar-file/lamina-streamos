#!/bin/bash
# build_wpe.sh: the hotel/cafe login page's browser: our own minimal WPE WebKit + lamina-portal-wpe,
# built in a debian:trixie container for this machine's architecture (amd64 or arm64), installed
# under /usr/lib/lamina-portal. Only what a login page needs: HTML, CSS, JavaScript, forms, cookies,
# TLS. Left out: video/audio (GStreamer), WebRTC, WebGL/WebXR, speech synthesis (flite), AVIF,
# JPEG XL, colour management, WOFF2, XSLT, PDF.js, spell checking, accessibility (ATK), gamepads,
# WebDriver, the remote inspector, the GPU process, the Wayland/headless/legacy (libwpe) platforms,
# docs, introspection. (JavaScriptCore is left as WebKit builds it: turning off its top JIT tier or
# WebAssembly does not compile in 2.54.)
#
# Output: work/wpe/lamina-portal-wpe-<arch>.tar.xz (the /usr/lib/lamina-portal tree), work/wpe/size.txt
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
# Our own slim ICU (Debian's libicu76 is 37.5 MB, mostly data for every language): ICU 76.1 with
# portal/icu-filter.json (English locales; no CJK/Thai dictionaries, legacy converters, names,
# transliteration...), and libxml2 + HarfBuzz built against it (Debian's both pull in libicu76).
# All three live in /usr/lib/lamina-portal/lib beside WebKit.
get() { [ -f "dl/$2" ] || curl -fsSL --retry 3 -o "dl/$2" "$1"; echo "$3  dl/$2" | sha256sum -c -; }
get https://github.com/unicode-org/icu/releases/download/release-76-1/icu4c-76_1-src.tgz icu4c-76_1-src.tgz dfacb46bfe4747410472ce3e1144bf28a102feeaa4e3875bac9b4c6cf30f4f3e
get https://github.com/unicode-org/icu/releases/download/release-76-1/icu4c-76_1-data.zip icu4c-76_1-data.zip 133ae58a67d68b46f7296822904cd3c30126a0b4b2f65f0f905e7f47c0ef9e47
get https://download.gnome.org/sources/libxml2/2.13/libxml2-2.13.5.tar.xz libxml2-2.13.5.tar.xz 74fc163217a3964257d3be39af943e08861263c4231f9ef5b496b6f6d4c7b2b6
get https://github.com/harfbuzz/harfbuzz/releases/download/10.2.0/harfbuzz-10.2.0.tar.xz harfbuzz-10.2.0.tar.xz 620e3468faec2ea8685d32c46a58469b850ef63040b3565cde05959825b48227
CCACHE=${CCACHE_DIR:-$PWD/dl/ccache}
mkdir -p "$CCACHE"
docker run --rm -e WPE_VER="$WPE_VER" -e JOBS="${JOBS:-$(nproc)}" -v "$PWD:/repo" -v "$CCACHE:/ccache" -w /repo debian:trixie bash -euxo pipefail -c '
  apt-get -o Acquire::Retries=3 update -qq
  apt-get install -y -qq --no-install-recommends build-essential cmake ninja-build ccache gperf ruby perl python3 unifdef \
    pkg-config xz-utils ca-certificates file unzip meson libglib2.0-dev libsoup-3.0-dev libfreetype-dev \
    libfontconfig-dev libjpeg62-turbo-dev libpng-dev libwebp-dev libsqlite3-dev libepoxy-dev libgbm-dev \
    libdrm-dev libegl-dev libgles-dev libinput-dev libudev-dev libxkbcommon-dev libseccomp-dev libgcrypt20-dev \
    libtasn1-6-dev libatomic1 bubblewrap xdg-dbus-proxy >/dev/null
  export CCACHE_DIR=/ccache CCACHE_MAXSIZE=4G
  P=/usr/lib/lamina-portal
  export PKG_CONFIG_PATH=$P/lib/pkgconfig LDFLAGS="-Wl,-rpath,$P/lib"
  # slim ICU: the full data sources, then only what icu-filter.json keeps
  mkdir -p /src/icu && tar -C /src/icu -xzf dl/icu4c-76_1-src.tgz
  rm -rf /src/icu/icu/source/data && unzip -q dl/icu4c-76_1-data.zip -d /src/icu/icu/source
  (cd /src/icu/icu/source && ICU_DATA_FILTER_FILE=/repo/portal/icu-filter.json ./runConfigureICU Linux --prefix=$P \
     --disable-samples --disable-tests --disable-extras --disable-icuio --disable-layoutex --disable-static >/dev/null \
   && make -j"$JOBS" >/dev/null && make install >/dev/null)
  ls -la $P/lib/libicudata.so.76*
  (mkdir -p /src/xml && tar -C /src/xml -xJf dl/libxml2-2.13.5.tar.xz && cd /src/xml/libxml2-2.13.5 \
   && ./configure --prefix=$P --without-python --without-icu --without-lzma --without-http --without-ftp \
        --without-debug --disable-static >/dev/null && make -j"$JOBS" >/dev/null && make install >/dev/null)
  (mkdir -p /src/hb && tar -C /src/hb -xJf dl/harfbuzz-10.2.0.tar.xz && cd /src/hb/harfbuzz-10.2.0 \
   && meson setup build --prefix=$P --libdir=lib --buildtype=minsize -Dicu=enabled -Dglib=enabled -Dfreetype=enabled \
        -Dgobject=disabled -Dcairo=disabled -Dchafa=disabled -Dtests=disabled -Ddocs=disabled -Dutilities=disabled \
        -Dintrospection=disabled -Dbenchmark=disabled >/dev/null && ninja -C build >/dev/null && ninja -C build install >/dev/null)
  pkg-config --modversion icu-uc libxml-2.0 harfbuzz harfbuzz-icu
  mkdir -p /src && tar -C /src -xJf dl/wpewebkit-$WPE_VER.tar.xz
  cd /src/wpewebkit-$WPE_VER
  cmake -S . -B build -GNinja -DPORT=WPE -DCMAKE_BUILD_TYPE=MinSizeRel -DCMAKE_INSTALL_PREFIX=/usr/lib/lamina-portal \
    -DCMAKE_INSTALL_RPATH=/usr/lib/lamina-portal/lib -DCMAKE_PREFIX_PATH=/usr/lib/lamina-portal -DICU_ROOT=/usr/lib/lamina-portal \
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
  # our ICU, libxml2 and HarfBuzz go beside WebKit (libraries only)
  for l in libicuuc libicui18n libicudata libxml2 libharfbuzz libharfbuzz-icu; do
    cp -a $P/lib/$l.so* /out/usr/lib/lamina-portal/lib/
  done
  strip --strip-unneeded /out/usr/lib/lamina-portal/lib/libicu*.so.* /out/usr/lib/lamina-portal/lib/libxml2.so.* /out/usr/lib/lamina-portal/lib/libharfbuzz*.so.* 2>/dev/null || true
  # the launcher, against what was just installed under /out: copies of its .pc files pointed at
  # /out/usr/lib/lamina-portal (a pkg-config sysroot would move the system ones, glib, too); then the
  # headers and .pc files go
  mkdir -p /tmp/pc
  for f in /out/usr/lib/lamina-portal/lib/pkgconfig/*.pc; do
    sed "s|/usr/lib/lamina-portal|/out/usr/lib/lamina-portal|g" "$f" > "/tmp/pc/$(basename "$f")"
  done
  export PKG_CONFIG_PATH=/tmp/pc:/usr/lib/lamina-portal/lib/pkgconfig
  pkg-config --list-all | grep -i wpe
  mkdir -p /out/usr/lib/lamina-portal/bin
  gcc -Os -o /out/usr/lib/lamina-portal/bin/lamina-portal-wpe /repo/portal/lamina-portal-wpe.c \
    $(pkg-config --cflags --libs wpe-webkit-2.0 wpe-platform-2.0 wpe-platform-drm-2.0) -Wl,-rpath,/usr/lib/lamina-portal/lib
  strip /out/usr/lib/lamina-portal/bin/lamina-portal-wpe
  rm -rf /out/usr/lib/lamina-portal/include /out/usr/lib/lamina-portal/lib/pkgconfig /out/usr/lib/lamina-portal/share/doc
  # the size, honestly: the tree + the Debian packages it needs that the base image does not have
  cd /out/usr/lib/lamina-portal
  du -sh . ; du -ah . | sort -h | tail -15
  for f in $(find . -type f -perm -u+x) $(find . -name "*.so*" -type f); do ldd "$f" 2>/dev/null; done \
    | awk "/=> \//{print \$3}" | sort -u | grep -v /usr/lib/lamina-portal | xargs -r readlink -f | xargs -r dpkg -S 2>/dev/null \
    | cut -d: -f1 | sort -u > /repo/work/wpe/runtime-packages.txt
  # programs WebKit runs (not linked, so ldd misses them): its sandbox; without bwrap the browser
  # stops at once (feat CI run 18)
  { cat /repo/work/wpe/runtime-packages.txt; echo bubblewrap; echo xdg-dbus-proxy; } | sort -u > /tmp/rp
  mv /tmp/rp /repo/work/wpe/runtime-packages.txt
  { echo "tree: $(du -sk . | cut -f1) KB"; echo "runtime packages:"; for p in $(cat /repo/work/wpe/runtime-packages.txt); do
      echo "  $p $(dpkg-query -W -f "\${Installed-Size}" "$p") KB"; done; } > /repo/work/wpe/size.txt
  cat /repo/work/wpe/size.txt
  tar -C /out -cJf /repo/work/wpe/lamina-portal-wpe-$(dpkg --print-architecture).tar.xz usr/lib/lamina-portal
  chmod -R a+rwX /repo/work/wpe /ccache
'
ls -la work/wpe
