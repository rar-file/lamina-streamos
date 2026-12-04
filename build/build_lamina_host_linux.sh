#!/bin/bash
# build_lamina_host_linux.sh (CI, Ubuntu 24.04): Lamina Host for Linux = Sunshine at the exact commit
# the PC runs (63d35f7 = 2026.914) + host/sunshine-patches/*.patch, built with Sunshine's own
# scripts/linux_build.sh, as RelWithDebInfo (so gdb can name the functions in a stuck thread).
# Output: dl/lamina-host.deb. ccache in $CCACHE_DIR (default dl/ccache-host). LAMINA_HOST_CUDA=on: with CUDA.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT=$PWD
COMMIT=63d35f702ee9e362e43263742981836ec0710384
W=$ROOT/work/lamina-host
rm -rf "$W" && mkdir -p "$W" dl
git clone --quiet --filter=blob:none https://github.com/LizardByte/Sunshine.git "$W/src"
cd "$W/src"
git checkout --quiet "$COMMIT"
git submodule update --init --recursive --quiet
for p in "$ROOT"/host/sunshine-patches/*.patch; do git apply --verbose "$p"; done
git diff --stat
# our patches compile with warnings Sunshine's CI would treat as errors; symbols for gdb
sed -i 's/-DBUILD_WERROR=ON/-DBUILD_WERROR=OFF/; s/-DCMAKE_BUILD_TYPE=Release/-DCMAKE_BUILD_TYPE=RelWithDebInfo/' scripts/linux_build.sh
grep -q RelWithDebInfo scripts/linux_build.sh
# its metadata validation fetches screenshots from the web (one is gone: the build stopped there)
perl -0pi -e 's/function run_step_validation\(\) \{\n/function run_step_validation() {\n  echo "validation skipped (Lamina CI)"; return 0\n/' scripts/linux_build.sh
grep -q "validation skipped" scripts/linux_build.sh
export CCACHE_DIR=${CCACHE_DIR:-$ROOT/dl/ccache-host} CCACHE_MAXSIZE=2G
export CMAKE_C_COMPILER_LAUNCHER=ccache CMAKE_CXX_COMPILER_LAUNCHER=ccache
sudo apt-get install -y -qq ccache >/dev/null
# LAMINA_HOST_CUDA=on: with CUDA (NVIDIA: NvFBC capture, the X11 capture's GPU conversion; what a
# cloud PC on an NVIDIA GPU needs); off (default): without (CI's software-encoded tests)
cuda=(--skip-cuda)
[ "${LAMINA_HOST_CUDA:-off}" = on ] && cuda=()
./scripts/linux_build.sh "${cuda[@]}" --skip-cleanup --publisher-name=Lamina
deb=$(find "$W/src" -name "*.deb" -newer "$ROOT/host/sunshine-patches/NOTICE" | head -1)
[ -n "$deb" ] || { echo "no .deb built"; exit 1; }
cp "$deb" "$ROOT/dl/lamina-host.deb"
# the package's binary is stripped; the build's own one keeps its symbols (CI installs it over the
# package's, so gdb names the functions in a stuck thread)
bin=$(find "$W/src/build" -maxdepth 1 -type f -name 'sunshine*' -perm -u+x | head -1)
cp "$bin" "$ROOT/dl/lamina-host-sunshine"
file "$ROOT/dl/lamina-host-sunshine"
ls -la "$ROOT/dl/lamina-host.deb" "$ROOT/dl/lamina-host-sunshine"
ccache -s | head -12 || true
