#!/bin/bash
# get_sunshine.sh: Sunshine for Ubuntu 24.04 (also Linux Mint 22), the same release the owner's PC
# runs (2026.914), pinned by SHA-256 -> dl/sunshine.deb. CI and cloud PCs only.
set -euo pipefail
cd "$(dirname "$0")/.."
VER=2026.914.233613
SHA256=c38e9c705f650f8705f61702717e99bec34044c5028fcb8f23a08fe041292c21
mkdir -p dl
[ -f dl/sunshine.deb ] || curl -fsSL --retry 3 -o dl/sunshine.deb \
    "https://github.com/LizardByte/Sunshine/releases/download/v$VER/sunshine_$VER-1+ubuntu24.04_amd64.deb"
echo "$SHA256  dl/sunshine.deb" | sha256sum -c -
