#!/usr/bin/env bash
# Copy an nghttp3 release into runtime/third_party/nghttp3.
#
#   scripts/vendor-nghttp3.sh VERSION SHA256
#   scripts/vendor-nghttp3.sh 1.20.0 f1a1...7864
#
# SHA256 is that of nghttp3-VERSION.tar.xz, from the release's checksums.txt.
# The script stops if the download does not match it.  Everything upstream is
# replaced and copied unmodified; config.h and UPSTREAM.md there are ours and
# are left alone (update the tag, commit and checksum in UPSTREAM.md by hand).
# Afterwards: scripts/quic-tls-test.sh --h3 --sanitize
set -euo pipefail
[ $# -eq 2 ] || { sed -n '2,/^set /p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2; exit 2; }
version=$1 want=$2
case "$version" in
  *[!0-9.]*|*.*.*.*|.*|*.) echo "vendor-nghttp3.sh: bad version '$version'" >&2; exit 2 ;;
  *.*.*) ;;
  *) echo "vendor-nghttp3.sh: bad version '$version'" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
dst=$root/runtime/third_party/nghttp3
work=$(mktemp -d "${TMPDIR:-/tmp}/march-nghttp3.XXXXXX")
trap 'rm -rf "$work"' EXIT

url=https://github.com/ngtcp2/nghttp3/releases/download/v$version/nghttp3-$version.tar.xz
curl -fsSL --retry 3 -o "$work/nghttp3.tar.xz" "$url"
if command -v sha256sum >/dev/null; then got=$(sha256sum "$work/nghttp3.tar.xz"); else got=$(shasum -a 256 "$work/nghttp3.tar.xz"); fi
got=${got%% *}
[ "$got" = "$want" ] || { echo "vendor-nghttp3.sh: checksum mismatch for $url: got $got, want $want" >&2; exit 1; }
mkdir "$work/x"
tar -xJf "$work/nghttp3.tar.xz" -C "$work/x"
src=$work/x/nghttp3-$version

# Assemble the copy first, so a file missing upstream leaves the tree alone.
new=$work/new
mkdir -p "$new/lib/includes/nghttp3" "$new/lib/sfparse"
cp "$src/COPYING" "$new/"
cp "$src"/lib/*.c "$src"/lib/*.h "$new/lib/"
cp "$src/lib/includes/nghttp3/nghttp3.h" "$new/lib/includes/nghttp3/"
cp "$src/lib/sfparse/COPYING" "$src/lib/sfparse/sfparse.c" "$src/lib/sfparse/sfparse.h" "$new/lib/sfparse/"

# version.h is what upstream's configure step makes from version.h.in.
IFS=. read -r major minor patch <<<"$version"
num=$(printf '0x%02x%02x%02x' "$major" "$minor" "$patch")
sed -e "s/@PACKAGE_VERSION@/$version/" -e "s/@PACKAGE_VERSION_NUM@/$num/" \
  "$src/lib/includes/nghttp3/version.h.in" > "$new/lib/includes/nghttp3/version.h"

mkdir -p "$dst"
rm -rf "$dst/lib" "$dst/COPYING"
cp -R "$new/." "$dst/"
echo "nghttp3 $version: $(ls "$dst"/lib/*.c | wc -l | tr -d ' ') library sources in runtime/third_party/nghttp3"
