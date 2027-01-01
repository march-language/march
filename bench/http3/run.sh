#!/usr/bin/env bash
# HTTP/3 throughput and the server's CPU, on loopback (Linux).
#
#   bench/http3/run.sh [SERVER_BINARY]...
#
# Without a binary it compiles bench/http3/server.march.  To compare two builds,
# name both.  Needs OpenSSL 3.5 (MARCH_OPENSSL_PREFIX names one that is not the
# system's).  MARCH_BIN: the compiler; default: this tree's build.
#
#   SERVER_CPUS=0-1 CLIENT_CPUS=2-3   the halves of a machine with 4 (default)
#   SECONDS_EACH=4   CASES="big up small"   CONNS=8   KEEP=DIR (build there, once)
#
# big: downloads of 4 MB.  up: uploads of 4 MB.  small: 5-byte answers.
# "s/GiB" and "us/req" are the CPU time of the server's process, user and system.
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
march=${MARCH_BIN:-$root/_build/default/bin/main.exe}
work=${KEEP:-$(mktemp -d "${TMPDIR:-/tmp}/march-bench-h3.XXXXXX")}
mkdir -p "$work"; work=$(cd "$work" && pwd)
srv=
trap '[ -z "$srv" ] || kill -9 $srv 2>/dev/null || true; [ -n "${KEEP:-}" ] || rm -rf "$work"' EXIT
ncpu=$(nproc)
scpus=${SERVER_CPUS:-0-$((ncpu / 2 - 1))} ccpus=${CLIENT_CPUS:-$((ncpu / 2))-$((ncpu - 1))}
threads=$(taskset -c "$ccpus" nproc)

if [ -n "${MARCH_OPENSSL_PREFIX:-}" ]; then
  ssl=(-I"$MARCH_OPENSSL_PREFIX/include" -L"$MARCH_OPENSSL_PREFIX/lib" -Wl,-rpath,"$MARCH_OPENSSL_PREFIX/lib" -lssl -lcrypto)
else read -r -a ssl <<<"$(pkg-config --cflags --libs openssl)"; fi
rt=$root/runtime ng=$root/runtime/third_party/ngtcp2
if [ ! -x "$work/load" ] || [ "$root/bench/http3/load.c" -nt "$work/load" ] || [ "$rt/march_quic_sock.c" -nt "$work/load" ]; then
  "${CC:-cc}" -std=gnu11 -O2 -fno-strict-aliasing -fwrapv -w -DHAVE_CONFIG_H -DNGTCP2_STATICLIB \
    -I"$rt" -I"$ng" -I"$ng/lib/includes" -I"$ng/lib" -I"$ng/crypto/includes" -I"$ng/crypto" -o "$work/load" \
    "$root/bench/http3/load.c" "$rt/march_quic_engine.c" "$rt/march_quic_sock.c" \
    "$ng"/lib/*.c "$ng"/crypto/shared.c "$ng"/crypto/ossl/ossl.c "${ssl[@]}" -lpthread
fi
servers=("$@")
if [ $# = 0 ]; then
  "$march" --compile -o "$work/server" "$root/bench/http3/server.march" >"$work/server.log" 2>&1 || { cat "$work/server.log"; exit 1; }
  servers=("$work/server")
fi
[ -f "$work/key.pem" ] || openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
  -keyout "$work/key.pem" -out "$work/cert.pem" -subj /CN=localhost 2>/dev/null
export H3_CERT=$work/cert.pem H3_KEY=$work/key.pem
hz=$(getconf CLK_TCK)
cpu() { awk '{sub(/.*\) /, ""); print $12 + $13}' "/proc/$srv/stat"; }

echo "server on CPUs $scpus, client on $ccpus ($threads threads)"
one() { # NAME PATH CONNS STREAMS [UPLOAD]
  local name=$1 a=0 b=0 n bytes s line; shift
  exec 3< <(taskset -c "$ccpus" "$work/load" "$H3_PORT" "$1" "${SECONDS_EACH:-4}" "$threads" "${@:2}" 2>&1)
  while read -r line <&3; do
    case $line in start) a=$(cpu) ;; stop) b=$(cpu) ;; [0-9]*) read -r n bytes s <<<"$line" ;; *) echo "$name: $line"; return ;; esac
  done
  exec 3<&-
  awk -v name="$name" -v c=$(((b - a))) -v hz="$hz" -v n="$n" -v by="$bytes" -v s="$s" 'BEGIN {
    c /= hz
    if (by / (n + 1) > 1000) printf "  %-6s %7.2f Gbit/s  %6.2f s/GiB   %3.0f%% CPU\n", name, by * 8 / s / 1e9, c / (by / 2^30), 100 * c / s
    else printf "  %-6s %7.0f req/s   %6.1f us/req  %3.0f%% CPU\n", name, n / s, 1e6 * c / n, 100 * c / s }'
}
for bin in "${servers[@]}"; do
  export H3_PORT=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
  taskset -c "$scpus" "$bin" >"$work/out" 2>"$work/err" & srv=$!
  for _ in $(seq 100); do grep -q 'HTTP/3 on UDP' "$work/err" && break; sleep 0.05; done
  echo "$bin"
  for c in ${CASES:-big up small}; do
    case $c in
      big) one big /big "${CONNS:-4}" 1 ;;
      up) one up /up "${CONNS:-4}" 1 4194304 ;;
      small) one small /small "${CONNS:-4}" 20 ;;
    esac
  done
  kill $srv; wait $srv 2>/dev/null || true; srv=
done
