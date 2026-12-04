#!/bin/bash
# build_link.sh: the Lamina Link binaries, from tailscale.com v1.104.7 (BSD-3-Clause; the module
# zip from proxy.golang.org, pinned by SHA-256) + our patch in link/patches (control protocol over
# a WebSocket when TS_CONTROL_WEBSOCKET=1, because Cloudflare only passes WebSocket upgrades):
#   work/link/out/tailscaled, tailscale     for the image (linux/amd64)
#   work/link/out/lamina-hostlink.exe       the PC's side (windows/amd64, tsnet)
#   work/link/out/linkprobe.exe             a quick end-to-end check
#   work/link/out/lamina-hostlink           the same PC side for a Linux PC (a Lamina cloud PC; CI)
set -euxo pipefail
cd "$(dirname "$0")/.."
TS_VER=1.104.7
TS_ZIP_SHA256=28eea2f93d5cf492e3b16c2bd6f36cfa9956981f1f583fb4ffdda51cf54c4765
mkdir -p dl work
[ -f dl/tailscale-src.zip ] || curl -fsSL -o dl/tailscale-src.zip "https://proxy.golang.org/tailscale.com/@v/v${TS_VER}.zip"
echo "$TS_ZIP_SHA256  dl/tailscale-src.zip" | sha256sum -c -
rm -rf work/link && mkdir -p work/link/out
# GO_CACHE=<folder>: keep Go's module and build caches there (CI restores it between runs)
CACHE_ARGS=()
if [ -n "${GO_CACHE:-}" ]; then
    mkdir -p "$GO_CACHE/mod" "$GO_CACHE/build"
    CACHE_ARGS=(-v "$(cd "$GO_CACHE" && pwd):/gocache" -e GOMODCACHE=/gocache/mod -e GOCACHE=/gocache/build)
fi
docker run --rm -e TS_VER="$TS_VER" "${CACHE_ARGS[@]}" -v "$PWD:/repo" -w /repo golang:1.27 bash -euxo pipefail -c '
  apt-get update -qq && apt-get install -y -qq unzip patch >/dev/null
  mkdir -p /tmp/ts && unzip -q dl/tailscale-src.zip -d /tmp/ts
  SRC=/tmp/ts/tailscale.com@v$TS_VER
  chmod -R u+w "$SRC"
  for p in link/patches/*.patch; do patch -d "$SRC" -p1 --forward --batch < "$p"; done
  export GOTOOLCHAIN=auto CGO_ENABLED=0
  cd "$SRC"
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -ldflags "-s -w" -o /repo/work/link/out/tailscaled ./cmd/tailscaled
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -ldflags "-s -w" -o /repo/work/link/out/tailscale ./cmd/tailscale
  cd /repo/hostlink
  rm -rf tailscale-src && cp -r "$SRC" tailscale-src
  go test -count=1 .                                        # Lamina Host rules: pairing, lock on leave
  GOOS=windows GOARCH=amd64 go build -buildvcs=false -trimpath -ldflags "-s -w" -o /repo/work/link/out/lamina-hostlink.exe .
  GOOS=windows GOARCH=amd64 go build -buildvcs=false -trimpath -ldflags "-s -w" -o /repo/work/link/out/linkprobe.exe ./cmd/linkprobe
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -ldflags "-s -w" -o /repo/work/link/out/lamina-hostlink .   # a Linux PC (cloud PC, CI)
  rm -rf tailscale-src
  chmod -R a+rwX /repo/work/link
  [ ! -d /gocache ] || chmod -R a+rwX /gocache
'
ls -la work/link/out
