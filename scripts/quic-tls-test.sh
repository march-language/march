#!/usr/bin/env bash
# Build and run test/test_quic_tls.c, the vendored ngtcp2 over OpenSSL, or with
# --engine test/test_quic_engine.c, March's QUIC engine on top of it.
#
#   scripts/quic-tls-test.sh                        # as runtest does
#   scripts/quic-tls-test.sh --engine               # the engine's test
#   scripts/quic-tls-test.sh --h3                   # test/test_h3_conn.c: HTTP/3 on the engine
#   scripts/quic-tls-test.sh --threads [--tsan]    # test/test_quic_threads.c: its locking contract
#   scripts/quic-tls-test.sh --sock                 # test/test_quic_sock.c: the UDP sockets
#   scripts/quic-tls-test.sh --fuzz                 # test/fuzz_quic.c, seeded inputs
#   scripts/quic-tls-test.sh --libfuzzer -- ARGS    # the same under libFuzzer (scripts/fuzz-quic.sh)
#   scripts/quic-tls-test.sh --sanitize             # ASAN and UBSan, ngtcp2 included
#   scripts/quic-tls-test.sh --runtime-flags        # with march --compile's free/realloc defines
#   scripts/quic-tls-test.sh -- --seeds 2000        # arguments for the test
#   scripts/quic-tls-test.sh -- --only NAME --seed N   # replay one failure
#
#   QUIC_OPENSSL_PREFIX=DIR   use this OpenSSL (DIR/include, DIR/lib)
#   QUIC_REQUIRE=1            fail, not skip, without a usable OpenSSL or compiler
#   QUIC_KEEP=DIR             build in DIR and keep the binary there
#   CC=...                    the compiler
#
# It needs OpenSSL 3.5 or later (3.x): the first with an interface for QUIC.
# CI: the `quic-tls` job, and runtest on hosts that have it.
set -euo pipefail

sanitize=0 tsan=0 runtime_flags=0 libfuzzer=0 test=test_quic_tls
while [ $# -gt 0 ]; do
  case "$1" in
    --sanitize) sanitize=1; shift ;;
    --runtime-flags) runtime_flags=1; shift ;;
    --engine) test=test_quic_engine; shift ;;
    --h3) test=test_h3_conn; shift ;;
    --sock) test=test_quic_sock; shift ;;
    --fuzz) test=fuzz_quic; shift ;;
    --threads) test=test_quic_threads; shift ;;
    --tsan) tsan=1; shift ;;
    --libfuzzer) test=fuzz_quic libfuzzer=1 sanitize=1; shift ;;
    --) shift; break ;;
    -h|--help) sed -n '2,/^set /p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "quic-tls-test.sh: unknown argument $1 (test arguments go after --)" >&2; exit 2 ;;
  esac
done
root=$(cd "$(dirname "$0")/.." && pwd)
ng=$root/runtime/third_party/ngtcp2
h3=$root/runtime/third_party/nghttp3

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
    # The library beside those headers, not an older one the loader finds first.
    libdir=$(pkg-config --variable=libdir openssl)
    [ -n "$libdir" ] && ssl_libs+=(-Wl,-rpath,"$libdir")
  fi
fi
skip() { # REASON
  echo "SKIP quic-tls: $1"
  [ "${QUIC_REQUIRE:-0}" = 1 ] && exit 1
  exit 0
}
version=
if [ -n "$ssl_inc" ] && [ -f "$ssl_inc/openssl/opensslv.h" ]; then
  version=$(sed -n 's/^# *define OPENSSL_VERSION_STR "\([0-9.]*\)".*/\1/p' "$ssl_inc/openssl/opensslv.h")
  # 1.1.1 and older have only the long form.
  [ -n "$version" ] || version=$(sed -n 's/^# *define OPENSSL_VERSION_TEXT *"[^0-9"]*\([0-9][0-9.]*\).*/\1/p' "$ssl_inc/openssl/opensslv.h" | head -n 1)
fi
IFS=. read -r major minor _ <<<"${version:-0.0.0}"
if [ "$major" -ne 3 ] || [ "$minor" -lt 5 ]; then
  skip "OpenSSL ${version:-(none)} found, 3.5 or later (3.x) needed"
fi

# Apple's clang can hang in any ASAN program (seen on macOS 26); Homebrew's works.
read -r -a cc <<<"${CC:-cc}"   # CC may carry arguments ("ccache clang")
if [ $((sanitize + tsan)) -gt 0 ] && [ -z "${CC:-}" ] && [ "$(uname -s)" = Darwin ]; then
  for c in /opt/homebrew/opt/llvm/bin/clang /usr/local/opt/llvm/bin/clang; do
    if [ -x "$c" ]; then cc=("$c"); break; fi
  done
fi
command -v "${cc[0]}" >/dev/null || skip "no C compiler (${cc[0]})"
echo "quic-tls: OpenSSL $version, $("${cc[@]}" --version | head -n 1)"

if [ -n "${QUIC_KEEP:-}" ]; then
  mkdir -p "$QUIC_KEEP"; work=$(cd "$QUIC_KEEP" && pwd)
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/march-quic-tls.XXXXXX")
  trap 'rm -rf "$work"' EXIT
fi

# Headers alone prove little: link the library, run against it, and ask it its version.
cat > "$work/probe.c" <<'C'
#include <openssl/crypto.h>
#include <openssl/ssl.h>
int main(int argc, char **argv) {
  (void)argv;
  if (argc > 5) return SSL_set_quic_tls_cbs(NULL, NULL, NULL); /* link it, never call it */
  return OPENSSL_version_major() == 3 && OPENSSL_version_minor() >= 5 ? 0 : 1;
}
C
if ! "${cc[@]}" ${ssl_cflags[@]+"${ssl_cflags[@]}"} -o "$work/probe" "$work/probe.c" "${ssl_libs[@]}" 2>"$work/probe.log"; then
  skip "cannot link OpenSSL $version: $(grep -m 1 -iE 'error|not found|cannot find' "$work/probe.log")"
fi
"$work/probe" || skip "OpenSSL $version headers, but the library loaded at run time is not 3.5 or later"

# -fno-strict-aliasing -fwrapv: how march --compile builds every runtime file.
# NDEBUG stays unset, as in the runtime.
flags=(-std=gnu11 -g -O1 -fno-strict-aliasing -fwrapv -DHAVE_CONFIG_H -DNGTCP2_STATICLIB)
[ $sanitize = 1 ] && flags+=(-fsanitize=address,undefined -fno-sanitize-recover=undefined -fno-omit-frame-pointer)
[ $tsan = 1 ] && flags+=(-fsanitize=thread)
link=() quiet=()
[ $test = test_quic_threads ] && quiet=(-Wno-unused-function) link=(-lpthread)
if [ $libfuzzer = 1 ]; then flags+=(-fsanitize=fuzzer-no-link); link=(-fsanitize=fuzzer); fi
[ $test = test_quic_sock ] && quiet=(-Wno-unknown-warning-option -Wno-old-style-declaration) # march_scheduler.h
[ $test = fuzz_quic ] && quiet=(-Wno-unused-function) # it includes the engine test
[ $test = fuzz_quic ] && [ $libfuzzer = 0 ] && flags+=(-DFUZZ_QUIC_STANDALONE)
[ $test = test_h3_conn ] && quiet=(-Wno-unused-function -I"$h3/lib/includes") # so does this one
alloc=()
[ $runtime_flags = 1 ] && alloc=(-Dfree=march_free_any -Drealloc=march_realloc_any)
incs=(-I"$ng" -I"$ng/lib/includes" -I"$ng/lib" -I"$ng/crypto/includes" -I"$ng/crypto")
[ ${#ssl_cflags[@]} -gt 0 ] && incs+=("${ssl_cflags[@]}")

jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)
objs=() pids=() ok=1
reap() { local p; for p in ${pids[@]+"${pids[@]}"}; do wait "$p" || ok=0; done; pids=(); }
compile() { # SRC FLAGS...
  local src=$1 obj; shift
  obj=$work/$(basename "$src" .c).o
  objs+=("$obj")
  "${cc[@]}" "${flags[@]}" "$@" "${incs[@]}" -c -o "$obj" "$src" &
  pids+=($!)
  [ ${#pids[@]} -lt "$jobs" ] || reap
}
for f in "$ng"/lib/*.c; do compile "$f" -DBUILDING_NGTCP2 ${alloc[@]+"${alloc[@]}"}; done
compile "$ng/crypto/shared.c" ${alloc[@]+"${alloc[@]}"}
compile "$ng/crypto/ossl/ossl.c" ${alloc[@]+"${alloc[@]}"}
if [ $test = test_h3_conn ]; then
  # nghttp3 has a config.h of its own: look there first.
  for f in "$h3"/lib/*.c "$h3/lib/sfparse/sfparse.c"; do
    compile "$f" -DBUILDING_NGHTTP3 -DNGHTTP3_STATICLIB -I"$h3" -I"$h3/lib/includes" -I"$h3/lib" ${alloc[@]+"${alloc[@]}"}
  done
  for f in march_h2_conn march_h2_frame march_hpack; do compile "$root/runtime/$f.c" -Wall -Wextra ${alloc[@]+"${alloc[@]}"}; done
fi
srcs=("$root/test/quic_sim.c" "$root/test/$test.c")
for f in "${srcs[@]}"; do
  compile "$f" -Wall -Wextra ${quiet[@]+"${quiet[@]}"} -I"$root/runtime" ${alloc[@]+"${alloc[@]}"}
done
# The test seals frames of its own choosing: see mq_test_encrypt.
[ $test != test_quic_tls ] && [ $test != test_quic_sock ] && compile "$root/runtime/march_quic_engine.c" -Wall -Wextra \
  -Dngtcp2_crypto_encrypt_cb=mq_test_encrypt ${alloc[@]+"${alloc[@]}"}
if [ $test = test_quic_sock ]; then
  # What stands on those sockets has code for macOS too, and no macOS test runs it.
  for f in march_quic march_h3_host; do
    "${cc[@]}" -std=gnu11 -fsyntax-only -Wall -Wextra "${quiet[@]}" -Wno-unused-parameter -Wno-deprecated-declarations \
      -DMARCH_QUIC -DHAVE_CONFIG_H -DNGTCP2_STATICLIB -DNGHTTP3_STATICLIB \
      -I"$root/runtime" -I"$h3/lib/includes" "${incs[@]}" "$root/runtime/$f.c" || ok=0
  done
fi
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
reap
[ $ok = 1 ] || { echo "quic-tls-test.sh: compile failed" >&2; exit 1; }
"${cc[@]}" "${flags[@]}" ${link[@]+"${link[@]}"} -o "$work/$test" "${objs[@]}" "${ssl_libs[@]}"
"$work/$test" "$@"
