#!/usr/bin/env bash
# Build and run test/test_quic_tls.c: the vendored ngtcp2 over OpenSSL.
#
#   scripts/quic-tls-test.sh                        # as runtest does
#   scripts/quic-tls-test.sh --sanitize             # ASAN and UBSan, ngtcp2 included
#   scripts/quic-tls-test.sh --runtime-flags        # with march --compile's free/realloc defines
#   scripts/quic-tls-test.sh -- --seeds 2000        # arguments for the test
#   scripts/quic-tls-test.sh -- --only NAME --seed N   # replay one failure
#
#   QUIC_OPENSSL_PREFIX=DIR   use this OpenSSL (DIR/include, DIR/lib)
#   QUIC_REQUIRE=1            fail, not skip, when there is no usable OpenSSL
#   QUIC_KEEP=DIR             build in DIR and keep the binary there
#   CC=...                    the compiler
#
# It needs OpenSSL 3.5 or later (3.x): the first with an interface for QUIC.
# CI: the `quic-tls` job, and runtest on hosts that have it.
set -euo pipefail

sanitize=0 runtime_flags=0
while [ $# -gt 0 ]; do
  case "$1" in
    --sanitize) sanitize=1; shift ;;
    --runtime-flags) runtime_flags=1; shift ;;
    --) shift; break ;;
    -h|--help) sed -n '2,/^set /p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "quic-tls-test.sh: unknown argument $1 (test arguments go after --)" >&2; exit 2 ;;
  esac
done
root=$(cd "$(dirname "$0")/.." && pwd)
ng=$root/runtime/third_party/ngtcp2

# OpenSSL: the named prefix, then Homebrew's openssl@3 (the order bin/main.ml's
# openssl_probe_flags uses), then pkg-config.  openssl@3 comes first because
# pkg-config may answer openssl@4.
ssl_cflags=() ssl_libs=() ssl_inc=
use_prefix() {
  ssl_inc=$1/include
  ssl_cflags=(-I"$1/include") ssl_libs=(-L"$1/lib" -Wl,-rpath,"$1/lib" -lssl -lcrypto)
}
if [ -n "${QUIC_OPENSSL_PREFIX:-}" ]; then
  use_prefix "$QUIC_OPENSSL_PREFIX"
else
  for d in /opt/homebrew/opt/openssl@3 /usr/local/opt/openssl@3; do
    if [ -f "$d/include/openssl/opensslv.h" ]; then use_prefix "$d"; break; fi
  done
  if [ -z "$ssl_inc" ] && pkg-config --exists openssl 2>/dev/null; then
    ssl_inc=$(pkg-config --variable=includedir openssl)
    read -r -a ssl_cflags <<<"$(pkg-config --cflags openssl)"
    read -r -a ssl_libs <<<"$(pkg-config --libs openssl)"
  fi
fi
version=
if [ -n "$ssl_inc" ] && [ -f "$ssl_inc/openssl/opensslv.h" ]; then
  version=$(sed -n 's/^# *define OPENSSL_VERSION_STR "\([0-9.]*\)".*/\1/p' "$ssl_inc/openssl/opensslv.h")
fi
IFS=. read -r major minor _ <<<"${version:-0.0.0}"
if [ "$major" -ne 3 ] || [ "$minor" -lt 5 ]; then
  echo "SKIP quic-tls: OpenSSL ${version:-(none)} found, 3.5 or later (3.x) needed"
  [ "${QUIC_REQUIRE:-0}" = 1 ] && exit 1
  exit 0
fi

# Apple's clang can hang in any ASAN program (seen on macOS 26); Homebrew's works.
cc=${CC:-cc}
if [ $sanitize = 1 ] && [ -z "${CC:-}" ] && [ "$(uname -s)" = Darwin ]; then
  for c in /opt/homebrew/opt/llvm/bin/clang /usr/local/opt/llvm/bin/clang; do
    if [ -x "$c" ]; then cc=$c; break; fi
  done
fi
echo "quic-tls: OpenSSL $version, $($cc --version | head -n 1)"

if [ -n "${QUIC_KEEP:-}" ]; then
  mkdir -p "$QUIC_KEEP"; work=$(cd "$QUIC_KEEP" && pwd)
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/march-quic-tls.XXXXXX")
  trap 'rm -rf "$work"' EXIT
fi

# -fno-strict-aliasing -fwrapv: how march --compile builds every runtime file.
# NDEBUG stays unset, as in the runtime.
flags=(-std=gnu11 -g -O1 -fno-strict-aliasing -fwrapv -DHAVE_CONFIG_H -DNGTCP2_STATICLIB)
[ $sanitize = 1 ] && flags+=(-fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer)
alloc=()
[ $runtime_flags = 1 ] && alloc=(-Dfree=march_free_any -Drealloc=march_realloc_any)
incs=(-I"$ng" -I"$ng/lib/includes" -I"$ng/lib" -I"$ng/crypto/includes" -I"$ng/crypto")
[ ${#ssl_cflags[@]} -gt 0 ] && incs+=("${ssl_cflags[@]}")

objs=() pids=()
compile() { # SRC FLAGS...
  local src=$1 obj; shift
  obj=$work/$(basename "$src" .c).o
  objs+=("$obj")
  "$cc" "${flags[@]}" "$@" "${incs[@]}" -c -o "$obj" "$src" &
  pids+=($!)
}
for f in "$ng"/lib/*.c; do compile "$f" -DBUILDING_NGTCP2 ${alloc[@]+"${alloc[@]}"}; done
compile "$ng/crypto/shared.c" ${alloc[@]+"${alloc[@]}"}
compile "$ng/crypto/ossl/ossl.c" ${alloc[@]+"${alloc[@]}"}
for f in "$root/test/quic_sim.c" "$root/test/test_quic_tls.c"; do
  compile "$f" -Wall -Wextra ${alloc[@]+"${alloc[@]}"}
done
if [ $runtime_flags = 1 ]; then
  # Stands in for runtime/march_alloc.h's pair; compiled without the defines.
  cat > "$work/alloc_shim.c" <<'C'
#include <stdlib.h>
void march_free_any(void *p);
void *march_realloc_any(void *p, size_t n);
void march_free_any(void *p) { free(p); }
void *march_realloc_any(void *p, size_t n) { return realloc(p, n); }
C
  compile "$work/alloc_shim.c"
fi
ok=1
for p in "${pids[@]}"; do wait "$p" || ok=0; done
[ $ok = 1 ] || { echo "quic-tls-test.sh: compile failed" >&2; exit 1; }
"$cc" "${flags[@]}" -o "$work/test_quic_tls" "${objs[@]}" "${ssl_libs[@]}"
"$work/test_quic_tls" "$@"
