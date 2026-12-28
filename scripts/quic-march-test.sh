#!/usr/bin/env bash
# March programs over QUIC (stdlib/quic.march, test/quic/): closing and errors,
# an echo server under load, idle connections, everything ending at once, an
# independent implementation (aioquic) in both directions, and a program that
# does not use QUIC, which must link nothing of it.
#
# Usage: scripts/quic-march-test.sh [--sanitize] [--tsan] [--load N]
#   --sanitize  build the programs with ASAN and UBSan
#   --tsan      build them with ThreadSanitizer
#   --load N    connections in the load test, of 10 streams each
#               (default 1000, or 100 under a sanitizer)
#
# Needs OpenSSL 3.5 or later (3.x); MARCH_OPENSSL_PREFIX=DIR names one that is
# not the system's.  Without it, or without aioquic (QUIC_PYTHON names a python
# that has it), the part that needs it prints SKIP, or fails when QUIC_REQUIRE=1.
# MARCH_BIN names the compiler; default: this tree's build.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
march=${MARCH_BIN:-$root/_build/default/bin/main.exe}
san= load=
while [ $# -gt 0 ]; do
  case $1 in
    --sanitize) san=1 ;;
    --tsan) san=thread ;;
    --load) load=$2; shift ;;
    *) echo "usage: quic-march-test.sh [--sanitize] [--tsan] [--load N]" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$load" ] || load=$([ -n "$san" ] && echo 100 || echo 1000)
[ -x "$march" ] || { echo "quic-march: no compiler at $march (dune build --root . bin/main.exe @test/stage-source-trees)" >&2; exit 2; }
case $march in /*) ;; *) march=$PWD/$march ;; esac
python=${QUIC_PYTHON:-python3}

work=$(mktemp -d "${TMPDIR:-/tmp}/march-quic.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
failed=0
fail() { echo "FAIL $*"; failed=1; }
skip() { echo "SKIP $*"; [ "${QUIC_REQUIRE:-0}" != 1 ] || failed=1; }

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
  -keyout key.pem -out cert.pem -subj /CN=localhost -addext subjectAltName=DNS:localhost 2>openssl.log ||
  { cat openssl.log; exit 1; }

if [ -n "$san" ]; then export MARCH_SANITIZE=$san; else unset MARCH_SANITIZE; fi
build() { "$march" --compile -o "$1" "$2" >"$1.log" 2>&1; } # NAME SOURCE

# Whether PROGRAM has a symbol that matches PATTERN.  Not `nm | grep -q`: grep
# stops at the first match, nm dies of SIGPIPE, and pipefail makes that "no".
has_symbol() { # PROGRAM PATTERN
  nm "$1" >"$1.sym" && [ -s "$1.sym" ] || { echo "quic-march: nm cannot read $1" >&2; exit 1; }
  grep -qE "$2" "$1.sym"
}
# Not just "quic", which is in the sanitizer's QuickCheckForUnpoisonedRegion.
quic_symbols='march_quic_|mq_endpoint_|mq_conn_|ngtcp2'

# A program without QUIC links none of it.
cat > plain.march <<'M'
mod Plain do
  needs IO
  fn main() do println("plain") end
end
M
build plain plain.march || { cat plain.log; exit 1; }
if has_symbol plain "$quic_symbols"; then fail "a program without QUIC has QUIC symbols"; else echo "ok nothing of QUIC in a program without it"; fi

# Nor does a file that uses nothing, though the compiler keeps all of the stdlib
# for it (hence a minute's build, once).  It must compile whatever the OpenSSL.
if [ -z "$san" ]; then
cat > tests.march <<'M'
mod Tests do
  test "nothing" do
    assert true
  end
end
M
build tests tests.march || { cat tests.log; exit 1; }
if has_symbol tests 'mq_endpoint_|ngtcp2'; then fail "a file with only tests has ngtcp2"; else echo "ok nor in a file with only tests"; fi
fi

if ! build closing "$root/test/quic/closing.march"; then
  if grep -q '^march: Quic is used, but' closing.log; then
    skip "quic-march: $(grep '^march: Quic is used' closing.log)"
    exit $failed
  fi
  cat closing.log; exit 1
fi
# The control: the same looks find it in a program that has it.
for s in march_quic_ mq_endpoint_ ngtcp2; do
  has_symbol closing $s || fail "closing.march has no $s symbol: the checks above see nothing"
done
pids=()
for p in chaos idle load peer; do
  build $p "$root/test/quic/$p.march" & pids+=($!)
  # Two at a time: each compiles in parallel already.
  if [ ${#pids[@]} -eq 2 ]; then for i in "${pids[@]}"; do wait "$i" || failed=1; done; pids=(); fi
done
[ $failed = 0 ] || { tail -n 30 ./*.log; exit 1; }

# TIMEOUT(1) is not on macOS.
within() { # SECONDS COMMAND...
  local s=$1; shift
  perl -e 'alarm shift; exec @ARGV or die "exec: $!"' "$s" "$@"
}
run() { # SECONDS LAST-LINE COMMAND...: exits 0, ends with that line, no FAIL
  local s=$1 want=$2 rc=0; shift 2
  within "$s" "$@" >out 2>err || rc=$?
  if [ $rc != 0 ] || [ "$(tail -n 1 out)" != "$want" ] || grep -q '^FAIL\|WARNING: ThreadSanitizer\|runtime error:' out err; then
    fail "$* (exit $rc)"; grep -v '^ok' out | tail -n 40; tail -n 80 err
  else
    echo "ok $* ($(grep -c '^ok' out || true) checks)"
  fi
}

ulimit -n "$((load * 4 + 256))" 2>/dev/null || true
if [ "$(ulimit -n)" != unlimited ] && [ "$(ulimit -n)" -lt $((load * 3 + 64)) ]; then
  skip "load: only $(ulimit -n) descriptors allowed, for $load connections"
else
  run 120 "ok $load connections of 10 streams" ./load "$load" 10 100
fi
run 60 done ./closing
for _ in 1 2 3; do run 60 "ok chaos" ./chaos 40; done

# Two quiet seconds: a driver that spins would use them all.
TIMEFORMAT='%U %S'
{ time run 60 "a client is waiting" ./idle; } 2>cpu
grep -q '^20 open$' out || fail "idle: $(head -n 1 out), want 20 open"
if [ -z "$san" ]; then
  used=$(tail -n 1 cpu | awk '{ print $1 + $2 }')
  if awk "BEGIN { exit !($used < 1) }"; then echo "ok idle connections: $used s of processor time"; else fail "idle connections used $used s of processor time"; fi
fi

if ! "$python" -c 'import aioquic' 2>/dev/null; then
  skip "aioquic: $python does not have it"
  exit $failed
fi
port() { # FILE
  for _ in $(seq 100); do
    if grep -q '^port ' "$1"; then sed -n 's/^port //p' "$1"; return; fi
    sleep 0.1
  done
  echo 0
}
within 60 ./peer server >server.out 2>server.err & srv=$!
run 60 "ok one way and back" "$python" "$root/test/quic/peer.py" client "$(port server.out)" cert.pem
wait $srv || fail "peer server (exit $?)"
[ "$(sed 1d server.out)" = "protocol echo
the peer closed the connection (code 17): thanks" ] || { fail "peer server"; cat server.out server.err; }

within 60 "$python" "$root/test/quic/peer.py" server cert.pem key.pem >server.out 2>server.err & srv=$!
run 60 done ./peer client "$(port server.out)" cert.pem
wait $srv || fail "peer.py server (exit $?)"
[ "$(sed 1d server.out)" = "ended 17 thanks" ] || { fail "peer.py server"; cat server.out server.err; }
exit $failed
