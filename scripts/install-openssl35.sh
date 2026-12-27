#!/usr/bin/env bash
# install-openssl35.sh: build a pinned OpenSSL 3.5 (static) into PREFIX, for
# testing QUIC on a system whose OpenSSL is older (Ubuntu 24.04 has 3.0):
#
#   scripts/install-openssl35.sh ~/.cache/march-openssl35
#   MARCH_OPENSSL_PREFIX=~/.cache/march-openssl35 scripts/quic-march-test.sh
#
# A PREFIX that already holds this version is left alone (exit 0).
set -euo pipefail
version=3.5.4
sha256=967311f84955316969bdb1d8d4b983718ef42338639c621ec4c34fddef355e99
[ $# = 1 ] || { echo "usage: install-openssl35.sh PREFIX" >&2; exit 2; }
case $1 in /*) prefix=$1 ;; *) prefix=$PWD/$1 ;; esac
if grep -qs "OPENSSL_VERSION_STR \"$version\"" "$prefix/include/openssl/opensslv.h" && [ -f "$prefix/lib/libssl.a" ]; then
  echo "install-openssl35: $prefix already holds $version"
  exit 0
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/openssl35.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -sSfL --retry 3 -o openssl.tar.gz \
  "https://github.com/openssl/openssl/releases/download/openssl-$version/openssl-$version.tar.gz"
got=$( (sha256sum openssl.tar.gz 2>/dev/null || shasum -a 256 openssl.tar.gz) | cut -d' ' -f1)
[ "$got" = "$sha256" ] || { echo "install-openssl35: sha256 $got, want $sha256" >&2; exit 1; }
tar xzf openssl.tar.gz
cd "openssl-$version"
{ ./Configure --prefix="$prefix" --openssldir="$prefix/ssl" --libdir=lib no-shared no-tests no-docs no-apps
  make -j"$(getconf _NPROCESSORS_ONLN)"
  make install_sw; } >"$work/log" 2>&1 || { tail -n 40 "$work/log" >&2; exit 1; }
echo "install-openssl35: $version in $prefix"
