#!/bin/bash
# build_me.sh: build the stream engine inside a debian:trixie container, so the binary matches
# the image: moonlight-embedded 2.7.1 (GPL-3.0, pure CLI GameStream client: no GUI, no dialogs)
# from its release tarball + our patches in engine/patches (see engine/NOTICE). The patched
# binary is also lamina-stream: the kiosk that owns the screen (KMS) and shows only our screens.
# Also records the self-test clip (1080p60 H.264, 4 slices, no B-frames, 20 Mbps CBR, like the
# PC sends) that lamina-stream can play through its real decode/present path.
# Output: work/me-root/ (an install tree for /usr/local + /usr/share/lamina)
#         work/me-runtime-packages.txt
set -euxo pipefail
cd "$(dirname "$0")/.."
ME_VER=2.7.1
ME_URL=https://github.com/moonlight-stream/moonlight-embedded/releases/download/v$ME_VER/moonlight-embedded-$ME_VER.tar.xz
ME_SHA256=bacbccd15ac01708f35da553eb1bcdccbc887545a6cf2bfcea3e87031dc7276c
mkdir -p dl work
[ -f dl/me.tar.xz ] || curl -fsSL -o dl/me.tar.xz "$ME_URL"
echo "$ME_SHA256  dl/me.tar.xz" | sha256sum -c -
# Our own FFmpeg (LGPL-2.1+): the same release as Debian 13's libavcodec61 (7.1.5, so the H.264/HEVC
# decoders behave the same), built with ONLY what lamina-stream uses: the H.264 + HEVC decoders and
# parsers, libavutil, libswscale. Debian's libavcodec61 drags in every encoder and codec library
# (x265, SVT-AV1, aom, codec2, rsvg, ...): ~135 MB on disk for two decoders. It also leaves room for
# the hardware decoders an ARM laptop needs (V4L2 request API / rkmpp), which Debian's build lacks.
FF_VER=7.1.5
FF_SHA256=de668509caf9e35e3cd162473441fdb29538c6d96ed080292b3cf9e6fc5d558f   # = Debian's ffmpeg_7.1.5.orig.tar.xz
[ -f dl/ffmpeg.tar.xz ] || curl -fsSL -o dl/ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-$FF_VER.tar.xz"
echo "$FF_SHA256  dl/ffmpeg.tar.xz" | sha256sum -c -
rm -rf work/me-root work/me-src work/ff-src; mkdir -p work/me-root work/me-src work/ff-src
docker run --rm -e FF_VER="$FF_VER" -v "$PWD/dl:/dl:ro" -v "$PWD/work:/work" -v "$PWD/engine:/engine:ro" debian:trixie bash -euxo pipefail -c '
  APT="-o Acquire::Retries=3"
  apt-get $APT update
  apt-get $APT install -y --no-install-recommends build-essential cmake pkg-config xz-utils ca-certificates patch nasm \
      libopus-dev libexpat1-dev libssl-dev libavahi-client-dev libcurl4-openssl-dev libevdev-dev \
      libudev-dev uuid-dev \
      libdrm-dev libfreetype-dev libasound2-dev ffmpeg libturbojpeg0-dev
  # (the ffmpeg command line is only for recording the self-test clip below; nothing links Debian libav*)
  ! ls /usr/include/*/libavcodec /usr/include/libavcodec >/dev/null 2>&1 || { echo "Debian libavcodec headers present"; exit 1; }
  tar -C /work/ff-src --strip-components=1 -xf /dl/ffmpeg.tar.xz
  FF_CONF="--prefix=/usr/local --enable-shared --disable-static --disable-programs --disable-doc --disable-debug
    --disable-autodetect --disable-everything --disable-network --enable-pthreads
    --disable-avformat --disable-avdevice --disable-avfilter --disable-swresample --disable-postproc
    --enable-decoder=h264,hevc --enable-parser=h264,hevc --enable-libdrm"
  (cd /work/ff-src && ./configure $FF_CONF && make -j"$(nproc)" && make install && make install DESTDIR=/work/me-root) 2>&1 | tail -25
  ldconfig
  rm -rf /work/me-root/usr/local/include /work/me-root/usr/local/lib/pkgconfig /work/me-root/usr/local/share/ffmpeg
  # LGPL: the licence, the exact source and how it was configured travel inside the image
  FD=/work/me-root/usr/share/doc/lamina-stream/ffmpeg
  mkdir -p $FD
  cp /work/ff-src/COPYING.LGPLv2.1 /work/ff-src/LICENSE.md $FD/
  printf "FFmpeg %s (LGPL-2.1-or-later), unmodified: https://ffmpeg.org/releases/ffmpeg-%s.tar.xz\nsha256 %s\nconfigured with: %s\n" \
    "$FF_VER" "$FF_VER" "$(sha256sum /dl/ffmpeg.tar.xz | awk "{print \$1}")" "$(echo $FF_CONF)" > $FD/SOURCE
  tar -C /work/me-src -xf /dl/me.tar.xz
  for p in /engine/patches/*.patch; do
    echo "== applying $p"
    patch -d /work/me-src -p1 --forward --batch < "$p"
  done
  cmake -S /work/me-src -B /work/me-src/build -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local \
        -DENABLE_SDL=OFF -DENABLE_X11=OFF -DENABLE_PULSE=OFF -DENABLE_CEC=OFF -DENABLE_LAMINA=ON
  cmake --build /work/me-src/build -j"$(nproc)" 2>&1 | tee /work/me-build.log
  grep -q "HAVE_LAMINA" /work/me-src/build/CMakeFiles/moonlight.dir/flags.make
  DESTDIR=/work/me-root cmake --install /work/me-src/build
  ln -sf moonlight /work/me-root/usr/local/bin/lamina-stream
  # lamina-calls: mic and camera of the Lamina for calls on the PC (our own program, engine/calls)
  gcc -O2 -Wall -Wextra -o /work/me-root/usr/local/bin/lamina-calls /engine/calls/lamina-calls.c -lasound -lopus -lturbojpeg -lpthread
  # its JPEG library travels with it in the layer (the base image does not have it)
  cp -L /usr/lib/x86_64-linux-gnu/libturbojpeg.so.0 /work/me-root/usr/local/lib/
  # GPL: licence, our notice and the exact patches travel inside the image
  D=/work/me-root/usr/share/doc/lamina-stream
  mkdir -p $D/patches
  cp /work/me-src/LICENSE $D/LICENSE
  cp /engine/NOTICE $D/NOTICE
  cp /engine/patches/*.patch $D/patches/
  # runtime packages = owners of every shared library the binary + its own libs need
  export LD_LIBRARY_PATH=/work/me-root/usr/local/lib
  for f in /work/me-root/usr/local/bin/moonlight /work/me-root/usr/local/lib/*.so*; do ldd "$f"; done \
    | awk "/=> \//{print \$3}" | sort -u | grep -v /work/ \
    | xargs -r -n1 readlink -f | xargs -r dpkg -S 2>/dev/null | cut -d: -f1 | sort -u > /work/me-runtime-packages.txt
  cat /work/me-runtime-packages.txt
  /work/me-root/usr/local/bin/moonlight help | head -5 || true

  # the self-test clip: noise on the lower half makes the encoder spend the whole 20 Mbps (a
  # busy picture); the upper half is mostly still, like a desktop (exercises changed-bands mode)
  mkdir -p /work/me-root/usr/share/lamina
  # the Debian ffmpeg command with the Debian libraries (ours have the same sonames and no encoders)
  LD_LIBRARY_PATH=/usr/lib/$(gcc -dumpmachine) ffmpeg -hide_banner -loglevel error -f lavfi \
    -i "testsrc2=size=1920x1080:rate=60,split[a][b];[b]crop=1920:540:0:540,noise=alls=12:allf=t+u[n];[a][n]overlay=0:540,format=yuv420p" -frames:v 240 \
    -c:v libx264 -profile:v high -preset veryfast -tune zerolatency -bf 0 -refs 1 -g 240 -keyint_min 240 \
    -sc_threshold 0 -x264-params "slices=4:nal-hrd=cbr" -b:v 20M -maxrate 20M -minrate 20M -bufsize 333k \
    -f h264 /work/me-root/usr/share/lamina/selftest-1080p60.h264
  ls -la /work/me-root/usr/share/lamina
  chmod -R a+rX /work/me-root /work/me-runtime-packages.txt /work/me-build.log
'
grep -iE "warning|error" work/me-build.log | grep -v "^--" | head -40 || true
find work/me-root -type f -o -type l | sed -n '1,30p'      # (sed reads it all: head would break find's pipe once there are more than 30 files)
