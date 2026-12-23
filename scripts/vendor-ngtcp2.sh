#!/usr/bin/env bash
# Copy an ngtcp2 release into runtime/third_party/ngtcp2.
#
#   scripts/vendor-ngtcp2.sh VERSION SHA256
#   scripts/vendor-ngtcp2.sh 1.27.0 47a4...c4d7
#
# SHA256 is that of ngtcp2-VERSION.tar.xz, from the release's checksums.txt.
# The script stops if the download does not match it.  Everything upstream is
# replaced and copied unmodified; config.h and UPSTREAM.md there are ours and
# are left alone (update the tag, commit and checksum in UPSTREAM.md by hand).
# Afterwards: scripts/quic-tls-test.sh --sanitize
set -euo pipefail
[ $# -eq 2 ] || { sed -n '2,/^set /p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2; exit 2; }
version=$1 want=$2
case "$version" in
  *[!0-9.]*|*.*.*.*|.*|*.) echo "vendor-ngtcp2.sh: bad version '$version'" >&2; exit 2 ;;
  *.*.*) ;;
  *) echo "vendor-ngtcp2.sh: bad version '$version'" >&2; exit 2 ;;
esac
root=$(cd "$(dirname "$0")/.." && pwd)
dst=$root/runtime/third_party/ngtcp2
work=$(mktemp -d "${TMPDIR:-/tmp}/march-ngtcp2.XXXXXX")
trap 'rm -rf "$work"' EXIT

url=https://github.com/ngtcp2/ngtcp2/releases/download/v$version/ngtcp2-$version.tar.xz
curl -fsSL --retry 3 -o "$work/ngtcp2.tar.xz" "$url"
if command -v sha256sum >/dev/null; then got=$(sha256sum "$work/ngtcp2.tar.xz"); else got=$(shasum -a 256 "$work/ngtcp2.tar.xz"); fi
got=${got%% *}
[ "$got" = "$want" ] || { echo "vendor-ngtcp2.sh: checksum mismatch for $url: got $got, want $want" >&2; exit 1; }
mkdir "$work/x"
tar -xJf "$work/ngtcp2.tar.xz" -C "$work/x"
src=$work/x/ngtcp2-$version

# Assemble the copy first, so a file missing upstream leaves the tree alone.
new=$work/new
mkdir -p "$new/lib/includes/ngtcp2" "$new/crypto/ossl" "$new/crypto/includes/ngtcp2"
cp "$src/COPYING" "$new/"
cp "$src"/lib/*.c "$src"/lib/*.h "$new/lib/"
cp "$src/lib/includes/ngtcp2/ngtcp2.h" "$new/lib/includes/ngtcp2/"
cp "$src/crypto/shared.c" "$src/crypto/shared.h" "$new/crypto/"
cp "$src/crypto/ossl/ossl.c" "$new/crypto/ossl/"
cp "$src/crypto/includes/ngtcp2/ngtcp2_crypto.h" \
   "$src/crypto/includes/ngtcp2/ngtcp2_crypto_ossl.h" "$new/crypto/includes/ngtcp2/"

# version.h is what upstream's configure step makes from version.h.in.
IFS=. read -r major minor patch <<<"$version"
num=$(printf '0x%02x%02x%02x' "$major" "$minor" "$patch")
sed -e "s/@PACKAGE_VERSION@/$version/" -e "s/@PACKAGE_VERSION_NUM@/$num/" \
  "$src/lib/includes/ngtcp2/version.h.in" > "$new/lib/includes/ngtcp2/version.h"

mkdir -p "$dst"
rm -rf "$dst/lib" "$dst/crypto" "$dst/COPYING"
cp -R "$new/." "$dst/"
echo "ngtcp2 $version: $(ls "$dst"/lib/*.c | wc -l | tr -d ' ') library sources in runtime/third_party/ngtcp2"
