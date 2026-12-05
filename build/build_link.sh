#!/bin/bash
# build_link.sh: the Lamina Link binaries, from tailscale.com v1.104.7 (BSD-3-Clause; the module
# zip from proxy.golang.org, pinned by SHA-256) + our patch in link/patches (control protocol over
# a WebSocket when TS_CONTROL_WEBSOCKET=1, because Cloudflare only passes WebSocket upgrades):
#   work/link/out/tailscaled, tailscale     for the image (linux/amd64)
#   work/link/out/lamina-hostlink.exe       the PC's side (windows/amd64, tsnet)
#   work/link/out/lamina-hostlink           the same for a Linux PC (a cloud PC; CI's fake PCs)
#   work/link/out/linkprobe.exe             a quick end-to-end check (or -get URL through the link)
#   work/link/out/update-feed               the update feed server (linux, tsnet; runs on the Lamina Link server)
set -euxo pipefail
cd "$(dirname "$0")/.."
TS_VER=1.104.7
TS_ZIP_SHA256=28eea2f93d5cf492e3b16c2bd6f36cfa9956981f1f583fb4ffdda51cf54c4765
mkdir -p dl work
[ -f dl/tailscale-src.zip ] || curl -fsSL -o dl/tailscale-src.zip "https://proxy.golang.org/tailscale.com/@v/v${TS_VER}.zip"
echo "$TS_ZIP_SHA256  dl/tailscale-src.zip" | sha256sum -c -
rm -rf work/link && mkdir -p work/link/out
docker run --rm -e TS_VER="$TS_VER" -v "$PWD:/repo" -w /repo golang:1.27 bash -euxo pipefail -c '
  apt-get update -qq && apt-get install -y -qq unzip patch >/dev/null
  mkdir -p /tmp/ts && unzip -q dl/tailscale-src.zip -d /tmp/ts
  SRC=/tmp/ts/tailscale.com@v$TS_VER
  chmod -R u+w "$SRC"
  for p in link/patches/*.patch; do patch -d "$SRC" -p1 --forward --batch < "$p"; done
  export GOTOOLCHAIN=auto CGO_ENABLED=0
  cd "$SRC"
  # ONE binary: tailscaled with the CLI built in ("tailscale" is a symlink to it), and only the
  # features Lamina Link uses (Tailscale build tags; everything else is left out):
  #   cli                        the tailscale command (lamina-link: up, status, version)
  #   osrouter                   the tailscale0 device + routes (lamina-stream reaches the PC at 100.x)
  #   nattraversal udptransport  direct peer-to-peer paths (otherwise every packet goes via a DERP relay)
  #   portmapper listenrawdisco  more direct paths through home routers (UPnP/NAT-PMP/PCP; raw disco)
  #   gro                        receive offload: less CPU per packet at streaming rates
  #   sdnotify                   tailscaled.service is Type=notify
  #   health ipnbus cliconndiag  status/health and "tailscale up" waiting for the login
  #   cachenetmap dnsresolvecache bakedroots   reconnect at boot even when DNS or the clock is not ready
  #   unixsocketidentity         only root may drive tailscaled (the kiosk user may not)
  # Left out, among others: logtail (it uploads logs to log.tailscale.com: never for Lamina Link),
  # ssh, taildrop, serve, drive, exit nodes, DNS/MagicDNS (lamina-link runs with --accept-dns=false),
  # iptables (--netfilter-mode=off), tpm, webclient, metrics, clientupdate. x86: 54.0 MB -> 18.4 MB.
  # (perf/link-small, by the optimiser)
  TS_KEEP=cli,osrouter,nattraversal,udptransport,portmapper,listenrawdisco,gro,sdnotify,health,ipnbus,cliconndiag,cachenetmap,dnsresolvecache,bakedroots,unixsocketidentity
  TS_TAGS=$(GOOS= GOARCH= go run ./cmd/featuretags --min --add=$TS_KEEP)
  echo "tailscaled build tags: $TS_TAGS"
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -tags "$TS_TAGS" -ldflags "-s -w" -o /repo/work/link/out/tailscaled ./cmd/tailscaled
  ln -sf tailscaled /repo/work/link/out/tailscale
  /repo/work/link/out/tailscale version | head -1        # the CLI really is in there (argv[0] = tailscale)
  # The tsnet programs (lamina-hostlink, linkprobe, update-feed): only the features they use (tsnet
  # needs serve + acme to compile), and above all WITHOUT logtail, which would upload their logs to
  # log.tailscale.com. lamina-hostlink.exe 22.8 -> 19.1 MB. (perf2/hostlink-min, by the optimiser)
  HL_KEEP=netstack,portmapper,nattraversal,udptransport,health,ipnbus,cachenetmap,dnsresolvecache,bakedroots,useproxy,serve,acme
  HL_TAGS=$(GOOS= GOARCH= go run ./cmd/featuretags --min --add=$HL_KEEP)
  echo "tsnet programs build tags: $HL_TAGS"
  cd /repo/hostlink
  rm -rf tailscale-src && cp -r "$SRC" tailscale-src
  go test -count=1 -run "Commitment|Pattern|Request|VddMode|VddSettings|LastCapture|HostUpdate" .     # Lamina Host pairing rules
  go test -count=1 ./cmd/update-feed      # the feed keeps the Laminas diagnostics within its limits
  GOOS=windows GOARCH=amd64 go build -buildvcs=false -trimpath -tags "$HL_TAGS" -ldflags "-s -w" -o /repo/work/link/out/lamina-hostlink.exe .
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -tags "$HL_TAGS" -ldflags "-s -w" -o /repo/work/link/out/lamina-hostlink .
  GOOS=windows GOARCH=amd64 go build -buildvcs=false -trimpath -tags "$HL_TAGS" -ldflags "-s -w" -o /repo/work/link/out/linkprobe.exe ./cmd/linkprobe
  GOOS=linux GOARCH=amd64 go build -buildvcs=false -trimpath -tags "$HL_TAGS" -ldflags "-s -w" -o /repo/work/link/out/update-feed ./cmd/update-feed
  # no log uploads from anything we build: built without logtail, and its uploader is not inside
  for b in tailscaled lamina-hostlink.exe lamina-hostlink linkprobe.exe update-feed; do
    go version -m /repo/work/link/out/$b | grep -q ts_omit_logtail || { echo "FATAL: $b built with logtail"; exit 1; }
    if grep -aq "logtail.(\*Logger).upload" /repo/work/link/out/$b; then echo "FATAL: logtail uploader in $b"; exit 1; fi
  done
  echo "no logtail in tailscaled, lamina-hostlink, linkprobe, update-feed"
  rm -rf tailscale-src
  chmod -R a+rwX /repo/work/link
'
ls -la work/link/out
