#!/bin/bash
# e2e_link_hostlink.sh: CI only. lamina-hostlink built for Linux (the PC's side of Lamina Link; the
# real one is Windows), from the same pinned tailscale.com source + patches as build_link.sh, for
# the Lamina Link end-to-end test:
#   work/link/out/lamina-hostlink        only the Tailscale features it uses, no logtail (as
#                                        perf2/hostlink-min builds it for the PC)
#   work/link/out/lamina-hostlink-full   every feature (as shipped before), to compare idle cost
set -euxo pipefail
cd "$(dirname "$0")/.."
TS_VER=$(sed -n 's/^TS_VER=//p' build/build_link.sh)
TS_ZIP_SHA256=$(sed -n 's/^TS_ZIP_SHA256=//p' build/build_link.sh)
HL_KEEP=netstack,portmapper,nattraversal,udptransport,health,ipnbus,cachenetmap,dnsresolvecache,bakedroots,useproxy,serve,acme
mkdir -p dl work/link/out
[ -f dl/tailscale-src.zip ] || curl -fsSL -o dl/tailscale-src.zip "https://proxy.golang.org/tailscale.com/@v/v${TS_VER}.zip"
echo "$TS_ZIP_SHA256  dl/tailscale-src.zip" | sha256sum -c -
docker run --rm -e TS_VER="$TS_VER" -e HL_KEEP="$HL_KEEP" -v "$PWD:/repo" -w /repo golang:1.27 bash -euxo pipefail -c '
  apt-get update -qq && apt-get install -y -qq unzip patch >/dev/null
  mkdir -p /tmp/ts && unzip -q dl/tailscale-src.zip -d /tmp/ts
  SRC=/tmp/ts/tailscale.com@v$TS_VER
  chmod -R u+w "$SRC"
  for p in link/patches/*.patch; do patch -d "$SRC" -p1 --forward --batch < "$p"; done
  export GOTOOLCHAIN=auto CGO_ENABLED=0
  HL_TAGS=$(cd "$SRC" && GOOS= GOARCH= go run ./cmd/featuretags --min --add=$HL_KEEP)
  cp -r /repo/hostlink /tmp/hl && rm -rf /tmp/hl/tailscale-src && cp -r "$SRC" /tmp/hl/tailscale-src
  cd /tmp/hl
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -tags "$HL_TAGS" -ldflags "-s -w" -o /repo/work/link/out/lamina-hostlink .
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -ldflags "-s -w" -o /repo/work/link/out/lamina-hostlink-full .
  go version -m /repo/work/link/out/lamina-hostlink | grep -q ts_omit_logtail
  chmod a+rwx /repo/work/link/out/lamina-hostlink /repo/work/link/out/lamina-hostlink-full
'
ls -la work/link/out/lamina-hostlink work/link/out/lamina-hostlink-full
