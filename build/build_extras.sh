#!/bin/bash
# build_extras.sh: one Lamina "extra" (a signed systemd-sysext image the layer lists; see
# guest/lamina-extras): Debian packages the fixed base does not have, as a read-only /usr overlay.
#
#   build_extras.sh OUTDIR NAME "PKG ..." [UNIT ...]
#     OUTDIR/NAME.raw        squashfs: usr/ of PKG and those of its dependencies the base lacks
#     OUTDIR/NAME.packages   the Debian packages in it, one per line
#     OUTDIR/extras.list     + "NAME SHA256 SIZE UNIT..." (UNITs are started when the extra is in use)
#   Extra files: build/extras/NAME/ is copied in on top (e.g. usr/lib/systemd/system/*.service).
#   BASE_PACKAGES (optional): the base's package list (one name per line); none of those is put
#   in, so an extra never shadows a base file with another version.
# Built in Debian 13 (trixie), like the base.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=${1:?outdir}; NAME=${2:?name}; PKGS=${3:?packages}; shift 3; UNITS="$*"
[[ "$NAME" =~ ^lamina-[a-z0-9-]{1,32}$ ]] || { echo "bad extra name $NAME (lamina-...)"; exit 1; }
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
BASE=${BASE_PACKAGES:-}
[ -z "$BASE" ] || BASE=$(cd "$(dirname "$BASE")" && pwd)/$(basename "$BASE")
docker run --rm -e NAME="$NAME" -e PKGS="$PKGS" -e HAVE_BASE="${BASE:+1}" \
    -v "$OUT:/out" -v "$PWD/build/extras:/add:ro" ${BASE:+-v "$BASE:/base-packages.txt:ro"} debian:trixie bash -euc '
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o Acquire::Retries=3 update -qq
  apt-get -o Acquire::Retries=3 install -y -qq --no-install-recommends squashfs-tools ca-certificates >/dev/null
  # PKGS and the dependencies this container does not have; minus what the base already has
  want=$(apt-get install --simulate --no-install-recommends $PKGS | awk "/^Inst /{print \$2}")
  if [ -n "$HAVE_BASE" ]; then want=$(printf "%s\n" $want | grep -vxF -f /base-packages.txt || true); fi
  echo "packages in $NAME: $want"
  echo $want | xargs -n1 > "/out/$NAME.packages"     # one per line, for the checks after
  mkdir -p /w/debs /w/root && cd /w/debs
  apt-get -o Acquire::Retries=3 download $want >/dev/null
  for d in *.deb; do dpkg-deb -x "$d" /w/root; done
  cd /w/root
  # merged /usr: anything under /bin /sbin /lib* goes to usr/; nothing outside usr/ is kept
  for d in bin sbin lib lib64 lib32; do
    if [ -d "$d" ] && [ ! -L "$d" ]; then mkdir -p "usr/$d"; cp -a "$d/." "usr/$d/"; rm -rf "$d"; fi
  done
  # a sysext covers /usr only: the /etc files of an extra are kept under usr/share/lamina-extras/NAME/etc
  # for whoever needs them (e.g. fontconfig for the login page: FONTCONFIG_PATH)
  if [ -d etc ]; then mkdir -p "usr/share/lamina-extras/$NAME" && cp -a etc "usr/share/lamina-extras/$NAME/"; fi
  find . -mindepth 1 -maxdepth 1 ! -name usr -exec rm -rf {} +
  # documentation goes, but every package keeps its copyright file (the licence notices Debian
  # ships with it, which go wherever its files go)
  if [ -d usr/share/doc ]; then
    find usr/share/doc -mindepth 1 \( -type f -o -type l \) ! -name copyright -delete
    find usr/share/doc -mindepth 1 -depth -type d -empty -delete
  fi
  rm -rf usr/share/man usr/share/info usr/share/lintian
  [ ! -d "/add/$NAME" ] || cp -a "/add/$NAME/." /w/root/
  # what dpkg triggers would have done on a real install (none run here): GSettings schemas are
  # read only in compiled form (without it glib-networking aborts: "No GSettings schemas are
  # installed on the system", client CI 4 Dec)
  if ls usr/share/glib-2.0/schemas/*.xml >/dev/null 2>&1; then
    apt-get -o Acquire::Retries=3 install -y -qq --no-install-recommends libglib2.0-bin >/dev/null
    glib-compile-schemas usr/share/glib-2.0/schemas
    echo "$NAME: GSettings schemas compiled"
  fi
  mkdir -p usr/lib/extension-release.d
  printf "ID=_any\nSYSEXT_LEVEL=1\n" > "usr/lib/extension-release.d/extension-release.$NAME"
  rm -f "/out/$NAME.raw"
  # no build time inside (file and image times fixed, no xattrs): the same packages make the same
  # image, so a release whose extras did not change asks no Lamina to download them again
  mksquashfs /w/root "/out/$NAME.raw" -all-root -noappend -comp xz -quiet -mkfs-time 0 -all-time 0 -no-xattrs
  chmod 0644 "/out/$NAME.raw"
'
sha=$(sha256sum "$OUT/$NAME.raw" | cut -d' ' -f1)
size=$(stat -c %s "$OUT/$NAME.raw")
touch "$OUT/extras.list"
grep -v "^$NAME " "$OUT/extras.list" > "$OUT/extras.list.tmp" || true
echo "$NAME $sha $size${UNITS:+ $UNITS}" >> "$OUT/extras.list.tmp"
mv "$OUT/extras.list.tmp" "$OUT/extras.list"
echo "extra $NAME: $size bytes, sha256 $sha${UNITS:+, units $UNITS}"
