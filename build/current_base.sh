#!/bin/bash
# current_base.sh: the Debian packages a new image's base has today (guest/packages.txt and its
# dependencies, plus what Debian itself starts with), one name per line, on stdout. The extras
# leave out only what both this and the delivered v0.7.0 base have: a new image's base is not a
# superset of v0.7.0's (modemmanager and libsoup were in v0.7.0's, not in today's).
set -euo pipefail
cd "$(dirname "$0")/.."
docker run --rm -v "$PWD/guest/packages.txt:/p.txt:ro" debian:trixie bash -c '
  sed -i "s/^Components: main$/Components: main non-free-firmware/" /etc/apt/sources.list.d/debian.sources
  apt-get -qq -o Acquire::Retries=3 update >/dev/null
  want=$(for p in $(grep -E "^[a-z0-9]" /p.txt); do apt-cache show "$p" >/dev/null 2>&1 && echo "$p"; done)
  { apt-get install -s --no-install-recommends $want | awk "/^Inst /{print \$2}"
    dpkg-query -W -f "\${Package}\n"; } | sort -u'
