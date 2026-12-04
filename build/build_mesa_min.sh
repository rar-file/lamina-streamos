#!/bin/bash
# build_mesa_min.sh: EXPERIMENT (perf2/mesa-min). A small Mesa for the Wi-Fi login page's browser
# (WPE needs EGL + GBM + GLES2), from Debian 13's own Mesa source (apt-get source, so the version
# and the checksums are Debian's), with only the drivers a Lamina can meet:
#   panfrost (+ kmsro)  Mali GPUs on Rockchip boards (RK3566 Mali-G52, RK3588 Mali-G610)
#   virgl               virtio-gpu with 3D (QEMU/KVM with virgl)
#   svga                VMware SVGA / VirtualBox VMSVGA (vmwgfx)
#   softpipe            everything else (bochs, virtio-gpu without 3D, any GPU without a driver):
#                       software rendering WITHOUT LLVM (llvmpipe would pull libLLVM, ~124 MB)
# No GLX/X11, no Vulkan, no video codecs, no glvnd: Mesa's own libEGL.so.1 / libGLESv2.so.2, meant
# to sit in the browser's private prefix. Output: work/mesa-min/<arch>/ (the files + sizes.txt)
#   build_mesa_min.sh [PREFIX]     (default /usr/lib/lamina-portal)
set -euo pipefail
cd "$(dirname "$0")/.."
PREFIX=${1:-/usr/lib/lamina-portal}
ARCH=$(uname -m)
OUT=$PWD/work/mesa-min/$ARCH
rm -rf "$OUT" && mkdir -p "$OUT"
# a DRM device on the runner (vkms, or the VM's own display-only device) for the GBM test
DRI=()
[ -d /dev/dri ] && DRI=(--device /dev/dri)
docker run --rm "${DRI[@]}" -e PREFIX="$PREFIX" -v "$OUT:/out" -v "$PWD/build:/b:ro" debian:trixie bash -euxo pipefail -c '
  export DEBIAN_FRONTEND=noninteractive
  sed -i "s/^Types: deb$/Types: deb deb-src/" /etc/apt/sources.list.d/debian.sources
  apt-get -o Acquire::Retries=3 update -qq
  apt-get -o Acquire::Retries=3 build-dep -y -qq mesa >/dev/null
  apt-get -o Acquire::Retries=3 install -y -qq --no-install-recommends dpkg-dev xz-utils >/dev/null
  mkdir -p /src && cd /src && apt-get -o Acquire::Retries=3 source -qq mesa >/dev/null
  cd /src/mesa-*/
  dpkg-parsechangelog -S Version > /out/debian-version.txt
  meson setup /build --prefix="$PREFIX" --libdir=lib --buildtype=release -Db_ndebug=true \
    -Dplatforms=wayland -Degl=enabled -Dgbm=enabled -Dgles1=disabled -Dgles2=enabled -Dopengl=true \
    -Dglx=disabled -Dglvnd=disabled -Dshared-glapi=enabled \
    -Dgallium-drivers=panfrost,virgl,svga,softpipe -Dvulkan-drivers= -Dvideo-codecs= \
    -Dllvm=disabled -Dlmsensors=disabled -Dvalgrind=disabled -Dlibunwind=disabled \
    -Dgallium-va=disabled -Dgallium-vdpau=disabled -Dgallium-xa=disabled \
    -Dgallium-opencl=disabled -Dgallium-rusticl=false -Dtools= -Dbuild-tests=false \
    > /out/meson-setup.txt 2>&1 || { tail -60 /out/meson-setup.txt; exit 1; }
  grep -A30 -i "^  *gallium" /out/meson-setup.txt | head -40 || true
  ninja -C /build > /out/ninja.txt 2>&1 || { tail -80 /out/ninja.txt; exit 1; }
  DESTDIR=/inst ninja -C /build install > /dev/null
  P=/inst$PREFIX
  # smoke test: GLES2 through EGL, surfaceless platform, softpipe (no GPU in a container)
  gcc -O2 -o /tmp/egltest /b/mesa_min_test.c -I"$P/include" -L"$P/lib" -lEGL -lGLESv2 -Wl,-rpath,"$P/lib"
  # (installed for $PREFIX, so here the libraries are found through LD_LIBRARY_PATH)
  LD_LIBRARY_PATH="$P/lib" LIBGL_DRIVERS_PATH="$P/lib/dri" /tmp/egltest > /out/smoke.txt 2>&1 || { cat /out/smoke.txt; exit 1; }
  cat /out/smoke.txt
  # EGL on GBM on each DRM device here: the way WPE draws on a Lamina (display-only devices such as
  # bochs, vkms or hyperv_drm must fall back to software rendering)
  gcc -O2 -o /tmp/gbmtest /b/mesa_min_gbm_test.c -I"$P/include" -L"$P/lib" -lEGL -lGLESv2 -lgbm -Wl,-rpath-link,"$P/lib"
  : > /out/gbm.txt
  for card in /dev/dri/card*; do
    [ -e "$card" ] || { echo "no DRM device in this container" >> /out/gbm.txt; break; }
    echo "== $card ($(basename "$(readlink -f /sys/class/drm/$(basename "$card")/device/driver)" 2>/dev/null))" >> /out/gbm.txt
    LD_LIBRARY_PATH="$P/lib" GBM_BACKENDS_PATH="$P/lib/gbm" /tmp/gbmtest "$card" >> /out/gbm.txt 2>&1 || echo "(exit $?)" >> /out/gbm.txt
  done
  cat /out/gbm.txt
  cd "$P"
  rm -rf include share lib/pkgconfig
  find . -name "*.so*" -type f -exec strip --strip-unneeded {} +
  find . \( -type f -o -type l \) -printf "%s %p\n" | sort -k2 > /out/files.txt
  du -sb . | cut -f1 > /out/bytes.txt
  tar -cJf /out/mesa-min.tar.xz .
  for f in $(find . -name "*.so*" -type f); do echo "-- $f"; ldd "$f" | awk "{print \$1}"; done > /out/needs.txt
  if grep -i llvm /out/needs.txt; then echo "FATAL: LLVM is in"; exit 1; fi
  # the Debian 13 packages these libraries need at run time (for the extra; the base has most)
  for f in $(find "$P/lib" -name "*.so*" -type f); do LD_LIBRARY_PATH="$P/lib" ldd "$f"; done     | awk "/=> \//{print \$3}" | grep -v "^$P" | sort -u > /tmp/libpaths
  while read -r l; do
    dpkg -S "$l" 2>/dev/null || dpkg -S "$(readlink -f "$l")" 2>/dev/null || dpkg -S "/usr$l" 2>/dev/null || echo "UNKNOWN: $l"
  done < /tmp/libpaths | grep -v "^diversion" | cut -d: -f1 | sort -u > /out/runtime-packages.txt
  if grep -q UNKNOWN /out/runtime-packages.txt; then cat /out/runtime-packages.txt; exit 1; fi
  { echo "== built in: $(. /etc/os-release; echo "$PRETTY_NAME"), $(ldd --version | head -1)"; cat /out/runtime-packages.txt; } | tee /out/runtime-packages-note.txt
'
{
  echo "Debian Mesa source: $(cat "$OUT/debian-version.txt")"
  echo "installed: $(cat "$OUT/bytes.txt") bytes in $(wc -l < "$OUT/files.txt") files"
  echo "as .tar.xz: $(stat -c %s "$OUT/mesa-min.tar.xz") bytes"
  echo "smoke test: $(tail -1 "$OUT/smoke.txt")"
  echo "EGL on GBM: $(grep -E '^==|^ok|^FAIL|exit' "$OUT/gbm.txt" | tr '\n' ' ')"
  echo "runtime packages (Debian 13): $(tr '\n' ' ' < "$OUT/runtime-packages.txt")"
  echo "libraries needed (outside Mesa): $(grep -v '^--' "$OUT/needs.txt" | sort -u | grep -v 'linux-vdso\|ld-linux' | tr '\n' ' ')"
} | tee "$OUT/sizes.txt"
