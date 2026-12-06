#!/bin/bash
# build_layer.sh: the Lamina layer = everything StreamOS updates, as one signed package.
#   tree     work/layer-tree/    VERSION, local/ (the engine: bin, lib, etc), share/ (fonts, self-test
#                                clip, qos.nft), libexec/ (our scripts + the updater), link/ (tailscaled,
#                                tailscale), etc/defaults.conf, doc/ (licences, notices, GPL patches)
#   package  work/layer/         layer-<v>.tar.xz + manifest.json (+ .sig) + VERSION
#   feed     work/feed/<channel>/ the same three files, ready to publish to the update feed
# Inputs (env): LAYER_VERSION (e.g. 0.7.0), LAYER_CHANNEL (default stable), BASE_VERSION (the base
#   it needs; default guest/base/BASE_VERSION), LAMINA_UPDATE_SIGNING_KEY (secret: base64 of the
#   ed25519 private key PEM; without it the manifest is unsigned), LINK_KEY_SHA256 (optional: a
#   fresh Lamina Link key published next to the manifest as link.key)
# Expects: work/me-root (build_me.sh), work/link/out (build_link.sh)
#
#   build_layer.sh pack TREE VERSION CHANNEL OUTDIR   package an existing tree (the update test)
#
# Extras (base packages a layer needs, as systemd-sysext images; see guest/lamina-extras): the tree's
# etc/extras.list names them ("name sha256 size [units]"; signed with the layer's file list); pack
# copies each listed image from EXTRAS_DIR (default work/extras) to OUTDIR/extras/<sha256>.raw and
# lists them in the manifest (name, sha256, size; "extras_bytes" is their total) so the feed serves
# them next to the layer.
set -euo pipefail          # never -x: the signing key passes through here
cd "$(dirname "$0")/.."
BASE_VERSION=${BASE_VERSION:-$(cat guest/base/BASE_VERSION)}

sign() {   # FILE -> FILE.sig, checked against the public key the images trust
    if [ -z "${LAMINA_UPDATE_SIGNING_KEY:-}" ]; then echo "no update signing key: $1 left unsigned"; return 0; fi
    local k
    k=$(mktemp); chmod 600 "$k"
    printf '%s' "$LAMINA_UPDATE_SIGNING_KEY" | base64 -d > "$k"
    openssl pkeyutl -sign -inkey "$k" -rawin -in "$1" -out "$1.sig"
    rm -f "$k"
    openssl pkeyutl -verify -pubin -inkey guest/base/lamina-update.pub.pem -rawin -in "$1" -sigfile "$1.sig" >/dev/null
    echo "signed $1"
}

pack() {   # TREE VERSION CHANNEL OUTDIR
    local tree=$1 ver=$2 ch=$3 out=$4
    [[ "$ver" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || { echo "bad version $ver"; exit 1; }
    mkdir -p "$out"
    printf '%s\n' "$ver" > "$tree/VERSION"
    # every file and its SHA-256 (re-checked at every boot by lamina-layer); the manifest signs it
    rm -f "$tree/SHA256SUMS" "$tree/manifest.json" "$tree/manifest.json.sig"
    (cd "$tree" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum | sed 's|^\([0-9a-f]\{64\}\) [ *]\./|\1  |') > "$out/SHA256SUMS.tmp"
    mv "$out/SHA256SUMS.tmp" "$tree/SHA256SUMS"
    export FILES_SHA256
    FILES_SHA256=$(sha256sum < "$tree/SHA256SUMS" | cut -d' ' -f1)
    local f="layer-$ver.tar.xz"
    tar -C "$tree" --sort=name --owner=0 --group=0 --numeric-owner --mtime='2026-12-01 00:00Z' -cf - . | xz -T0 -6 > "$out/$f"
    local size sha
    size=$(stat -c %s "$out/$f")
    sha=$(sha256sum "$out/$f" | cut -d' ' -f1)
    # the extras this layer lists, next to it
    local ed=${EXTRAS_DIR:-work/extras}
    rm -rf "$out/extras"
    if [ -s "$tree/etc/extras.list" ]; then
        mkdir -p "$out/extras"
        while read -r xn xs xz _; do
            [ -n "$xn" ] || continue
            local src
            src=$(ls "$ed"/*.raw 2>/dev/null | while read -r c; do [ "$(sha256sum "$c" | cut -d' ' -f1)" = "$xs" ] && echo "$c" && break; done)
            [ -n "$src" ] || { echo "extra $xn ($xs) is not in $ed"; exit 1; }
            [ "$(stat -c %s "$src")" = "$xz" ] || { echo "extra $xn: size differs from the list"; exit 1; }
            cp "$src" "$out/extras/$xs.raw"
        done < "$tree/etc/extras.list"
    fi
    python3 - "$out/manifest.json" "$ch" "$ver" "$f" "$size" "$sha" "$BASE_VERSION" "${LINK_KEY_SHA256:-}" "$tree/etc/extras.list" <<'PY'
import json, sys, time
o, ch, ver, f, size, sha, base, lks, xl = sys.argv[1:]
import os
m = {"format": 1, "channel": ch, "version": ver, "file": f, "size": int(size), "sha256": sha,
     "files_sha256": os.environ["FILES_SHA256"], "min_base": base,
     "built": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
if lks:
    m["link_key_sha256"] = lks
if os.path.exists(xl):
    ex = [l.split() for l in open(xl) if l.strip()]
    m["extras"] = [{"name": e[0], "sha256": e[1], "size": int(e[2])} for e in ex]
    m["extras_bytes"] = sum(int(e[2]) for e in ex)
open(o, "w").write(json.dumps(m, indent=1) + "\n")
PY
    sign "$out/manifest.json"
    printf '%s\n' "$ver" > "$out/VERSION"
    echo "layer v$ver (channel $ch): $size bytes, sha256 $sha"
}

if [ "${1:-}" = pack ]; then
    shift; pack "$@"; exit 0
fi

V=${LAYER_VERSION:?LAYER_VERSION}
CH=${LAYER_CHANNEL:-stable}
T=work/layer-tree
rm -rf "$T" work/layer work/feed
mkdir -p "$T/local" "$T/share" "$T/libexec" "$T/link" "$T/etc" "$T/doc/link"
cp -a work/me-root/usr/local/. "$T/local/"
rm -rf "$T/local/share/man"
cp -a work/me-root/usr/share/lamina/. "$T/share/"
# the 10 MB self-test clip is part of the base (/usr/share/lamina-base), never downloaded again
rm -f "$T/share/selftest-1080p60.h264"
cp -a work/me-root/usr/share/doc/lamina-stream "$T/doc/"
install -m 0644 guest/fonts/*.ttf guest/qos.nft "$T/share/"
install -m 0755 guest/lamina-start guest/lamina-link \
    guest/lamina-netd guest/lamina-update guest/lamina-extras guest/layer-boot \
    guest/lamina-power guest/lamina-linecheck guest/lamina-portal guest/lamina-portal-window \
    guest/lamina-4g guest/lamina-diag guest/lamina-audio-pick guest/lamina-live-switch "$T/libexec/"
python3 -m py_compile "$T/libexec/lamina-power" "$T/libexec/lamina-linecheck" "$T/libexec/lamina-portal" \
    && rm -rf "$T/libexec/__pycache__"
# the layer's own systemd units (layer-boot links them into /run/systemd/system at every start)
if [ -d guest/units ] && ls guest/units/* >/dev/null 2>&1; then
    mkdir -p "$T/units"
    install -m 0644 guest/units/* "$T/units/"
fi
# the extras this layer needs (built by build_extras.sh into work/extras; none = no list)
if [ -s "${EXTRAS_DIR:-work/extras}/extras.list" ]; then
    install -m 0644 "${EXTRAS_DIR:-work/extras}/extras.list" "$T/etc/extras.list"
fi
install -m 0644 guest/lamina-conf.sh "$T/libexec/"
install -m 0644 guest/defaults.conf "$T/etc/defaults.conf"
install -m 0755 work/link/out/tailscaled "$T/link/"
ln -sf tailscaled "$T/link/tailscale"          # one binary: the CLI is built into tailscaled
install -m 0644 link/NOTICE "$T/doc/link/NOTICE"
cat > "$T/doc/README" <<'EOF'
The Lamina layer: everything StreamOS updates (lamina-stream = patched moonlight-embedded,
GPL-3.0, see lamina-stream/; Lamina Link = tailscale.com + our patch, BSD-3-Clause, see link/;
our scripts; the settings defaults; fonts). Updates arrive as a new layer, signed by Lamina,
and are kept only if they start properly. The rest of the system (Debian) is the fixed base.
EOF
for f in "$T"/libexec/lamina-start "$T"/libexec/lamina-link \
         "$T"/libexec/lamina-netd "$T"/libexec/lamina-update "$T"/libexec/lamina-conf.sh \
         "$T"/libexec/lamina-extras "$T"/libexec/lamina-live-switch; do
    bash -n "$f"
done
find "$T" -type f | sed "s|^$T/||" | sort | head -60
du -sh "$T"
pack "$T" "$V" "$CH" work/layer
mkdir -p "work/feed/$CH"
cp work/layer/layer-"$V".tar.xz work/layer/manifest.json "work/feed/$CH/"
[ ! -d work/layer/extras ] || cp -r work/layer/extras "work/feed/$CH/"
cp work/me-root/usr/share/lamina/selftest-1080p60.h264 work/layer/   # for the base (provision.sh), not the feed
[ ! -f work/layer/manifest.json.sig ] || cp work/layer/manifest.json.sig "work/feed/$CH/"
ls -la work/layer "work/feed/$CH"
