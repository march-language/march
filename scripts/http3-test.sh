#!/usr/bin/env bash
# HttpServer.http3 end to end (test/h3/): a March server on the event loop and
# aioquic as the client.  Requests, slow and failing handlers, a client that
# changes its address, timeouts, the first and a renewed certificate, stopping,
# idle connections, what listen refuses, and a program without http3, which must
# link nothing of it.
#
# Usage: scripts/http3-test.sh [--sanitize]     with ASAN and UBSan
#
# Needs OpenSSL 3.5 or later (3.x); MARCH_OPENSSL_PREFIX=DIR names one that is not
# the system's.  Without it, or without aioquic (QUIC_PYTHON names a python that
# has it), prints SKIP, or fails when QUIC_REQUIRE=1.  MARCH_BIN names the
# compiler; default: this tree's build.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
march=${MARCH_BIN:-$root/_build/default/bin/main.exe}
san=
case ${1:-} in
  "") ;;
  --sanitize) san=1 ;;
  *) echo "usage: http3-test.sh [--sanitize]" >&2; exit 2 ;;
esac
[ -x "$march" ] || { echo "http3: no compiler at $march (dune build --root . bin/main.exe @test/stage-source-trees)" >&2; exit 2; }
case $march in /*) ;; *) march=$PWD/$march ;; esac
python=${QUIC_PYTHON:-python3}
client=$root/test/h3/client.py

work=$(mktemp -d "${TMPDIR:-/tmp}/march-http3.XXXXXX")
srv=
trap '[ -z "$srv" ] || kill -9 $srv 2>/dev/null || true; rm -rf "$work"' EXIT
cd "$work"
failed=0
fail() { echo "FAIL $*"; failed=1; }
skip() { echo "SKIP $*"; if [ "${QUIC_REQUIRE:-0}" = 1 ]; then exit 1; fi; }

# TIMEOUT(1) is not on macOS.
within() { # SECONDS COMMAND...
  local s=$1; shift
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$s" "$@"
}

if [ -n "$san" ]; then export MARCH_SANITIZE=$san LSAN_OPTIONS=exitcode=0; else unset MARCH_SANITIZE; fi
cat > without.march <<'M'
mod Without do
  needs IO.NetListen
  fn hello(conn) do conn |> HttpServer.text(200, "hello") end
  fn main() needs IO.NetListen do
    Authority.must(HttpServer.new(0)
    |> HttpServer.tls(HttpServer.TlsFiles("cert.pem", "key.pem"))
    |> HttpServer.http2() |> HttpServer.plug(hello) |> HttpServer.listen())
  end
end
M
"$march" --compile -o without without.march >without.log 2>&1 & w=$!
if ! "$march" --compile -o server "$root/test/h3/server.march" >server.log 2>&1; then
  wait $w || true
  if grep -q '^march: HttpServer.http3 is used, but' server.log; then
    skip "http3: $(grep '^march: HttpServer.http3 is used' server.log)"; exit 0
  fi
  cat server.log; exit 1
fi
wait $w || { cat without.log; exit 1; }
h3_symbols='nghttp3|ngtcp2|mq_endpoint_|march_h3_conn'
nm without >without.sym; nm server >server.sym
if grep -qE "$h3_symbols" without.sym; then fail "a server without http3 links it"; else echo "ok nothing of HTTP/3 in a server without it"; fi
# The control: the same look finds it where it is.
for s in nghttp3 ngtcp2 mq_endpoint_ march_h3_conn; do grep -q "$s" server.sym || fail "the server has no $s symbol: the check above sees nothing"; done

read -r port tls2 clear < <("$python" -c '
import socket
ss = [socket.socket() for _ in range(3)]
for s in ss: s.bind(("127.0.0.1", 0))
print(*[s.getsockname()[1] for s in ss])')
mkdir static
printf 'body { color: red }' >static/app.css
printf 'BROTLI-COPY' >static/app.css.br
export H3_PORT=$port H3_TLS2_PORT=$tls2 H3_CLEAR_PORT=$clear H3_STATIC=$work/static H3_CERT=$work/live-cert.pem H3_KEY=$work/live-key.pem

refused() { # NAME WANT ENV...
  local name=$1 want=$2 rc=0; shift 2
  within 10 env "$@" ./server >refused.log 2>&1 || rc=$?
  if [ $rc != 0 ] && [ $rc -lt 128 ] && grep -q "$want" refused.log; then echo "ok refused: $name"; else fail "$name (exit $rc)"; cat refused.log; fi
}
refused "http3 without tls" "http3 needs a certificate" H3_CASE=no_tls
refused "http3 on the thread-pool server" "this server needs the event-loop server" MARCH_HTTP_EVLOOP=0

"$python" -c 'import aioquic' 2>/dev/null || { skip "http3: $python has no aioquic"; exit $failed; }

make_cert() { # NAME
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
    -keyout "$1-key.pem" -out "$1.pem" -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>openssl.log ||
    { cat openssl.log; exit 1; }
}
install_cert() { cp "$1-key.pem" live-key.pem.new; cp "$1.pem" live-cert.pem.new; mv live-key.pem.new live-key.pem; mv live-cert.pem.new live-cert.pem; }
make_cert first; make_cert second

start() { ./server >>srv.out 2>>srv.err & srv=$!; }
wait_for() { # WHAT, in srv.err
  for _ in $(seq 100); do grep -q "$1" srv.err && return; sleep 0.1; done
  fail "the server never said: $1"; cat srv.err; exit 1
}
talk() { # SECONDS ARGS...
  local s=$1 rc=0; shift
  within "$s" "$python" "$client" "$@" >out 2>err || rc=$?
  cat out
  if [ $rc != 0 ] || [ "$(tail -n 1 out)" != done ] || grep -q '^FAIL' out; then
    fail "client.py $1 (exit $rc)"; tail -n 30 err; tail -n 30 srv.err
  fi
}

export MARCH_HTTP_EVLOOP_THREADS=4

# A UDP port that is taken: not shared with whoever has it, and the rest starts.
exec 4< <(exec "$python" -c '
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
s.bind(("0.0.0.0", int(sys.argv[1])))
print("bound", flush=True)
time.sleep(60)' "$port")
holder=$!
read -r _ <&4
start
wait_for "HTTP/3 on UDP port $port failed: Address already in use"
wait_for "event-loop threads running"
echo "ok a UDP port that is taken"
kill "$srv" "$holder"; wait "$srv" || true; srv=
exec 4<&-
: >srv.err

# It starts without a certificate, and answers once there is one.
start
# On Linux HTTP/3 has as many threads as TCP, up to 8; elsewhere it has one.
if [ "$(uname -s)" = Linux ]; then threads="4 threads"; else threads="1 thread"; fi
wait_for "HTTP/3 on UDP port $port ($threads)"
sleep 0.5
install_cert first
sleep 2.5
talk 15 cert "$port" first.pem
talk 90 run "$port" first.pem
talk 30 same "$port" first.pem
talk 60 roam "$port" first.pem

# A client that takes none of its answers.  Two are 8 MB, and over 4 MiB no
# handler starts: the 58 requests that follow wait.
before=$(grep -c '^big' srv.out || true)
talk 15 deaf "$port" first.pem
started=$(($(grep -c '^big' srv.out || true) - before))
if [ $started = 2 ]; then echo "ok a client that reads none of its answers gets no more made"
else fail "$started of 60 large answers made for a client that reads none (want 2)"; fi

# HTTP/2 beside it, on the same port number.
got=$(curl -sS --cacert first.pem --resolve "localhost:$port:127.0.0.1" "https://localhost:$port/meta" 2>&1) || true
case $got in "HTTP/2 https 127.0.0.1"|"HTTP/1.1 https 127.0.0.1") echo "ok TCP beside it: $got" ;; *) fail "TCP: $got" ;; esac

# Alt-Svc sends clients of the server's own port to HTTP/3.
alt() { # WANT CURL-ARGS...
  local want=$1 got; shift
  got=$(curl -sS -o /dev/null -D - --cacert first.pem --resolve "localhost:$port:127.0.0.1" --resolve "localhost:$tls2:127.0.0.1" "$@" 2>&1 |
    tr -d '\r' | tr A-Z a-z | grep -E '^alt-svc|^curl' | tr '\n' ' ') || true
  if [ "$got" = "$want" ]; then echo "ok Alt-Svc '${want% }': curl $*"; else fail "Alt-Svc '$got', want '$want': curl $*"; fi
}
own="alt-svc: h3=\":$port\" "
alt "$own" --http1.1 "https://localhost:$port/meta"
alt "$own" --http1.1 -I "https://localhost:$port/meta"
alt "$own" --http1.1 "https://localhost:$port/meta/slow"
if curl -V | grep -q HTTP2; then
  alt "$own$own" --http2 "https://localhost:$port/meta" -o /dev/null "https://localhost:$port/meta/slow"
  alt 'alt-svc: h3=":1" ' --http2 "https://localhost:$port/alt"
fi
alt 'alt-svc: h3=":1" ' --http1.1 "https://localhost:$port/alt"
alt '' "https://localhost:$tls2/meta"
alt '' "http://127.0.0.1:$clear/meta"

# A renewed certificate.
talk 25 swap "$port" first.pem second.pem second-key.pem "$work"
talk 15 cert "$port" second.pem

# 20 connections that wait for a handler: a loop that spins would use the two seconds.
# The handlers are back before this ends, or the stop below would wait for them and
# hide one that does not wait for its own answers.
if [ -z "$san" ] && [ -r "/proc/$srv/stat" ]; then
  within 60 "$python" "$client" hold "$port" second.pem 20 5 >held 2>&1 & h=$!
  for _ in $(seq 100); do ! grep -q ready held || break; sleep 0.1; done
  grep -q ready held || { fail "hold"; cat held; }
  ticks() { awk '{ print $14 + $15 }' "/proc/$srv/stat"; }
  a=$(ticks); sleep 2; b=$(ticks)
  wait $h || true
  if [ $((b - a)) -lt 40 ]; then echo "ok 20 quiet connections: $((b - a)) ticks in 2 s"; else fail "20 quiet connections used $((b - a)) ticks in 2 s"; fi
fi

talk 40 stop "$port" second.pem "$srv"
SECONDS=0; rc=0; wait "$srv" || rc=$?; srv=
[ $SECONDS -le 4 ] || fail "a client that takes nothing held the server up for $SECONDS s"
[ $rc = 0 ] && echo "ok the server ended" || { fail "the server ended with $rc"; tail -n 60 srv.err; }
# The pipeline and its list of plugs live as long as the process: two
# allocations, however many requests there were.
sed -i.bak -E '/^SUMMARY: AddressSanitizer: [0-9]+ byte\(s\) leaked in [12] allocation/d; /ERROR: LeakSanitizer/d' srv.err
if grep -E 'ERROR: |runtime error:|SUMMARY' srv.err; then fail "sanitizer"; tail -n 80 srv.err.bak; fi
exit $failed
