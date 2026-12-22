#!/bin/bash
# test/test_http_arena.sh
#
# HTTP Arena's checks for its `json`, `echo-ws` and `async` profiles
# (https://http-arena.com/docs/test-profiles/), against a compiled copy of
# examples/http_arena.march, in each server mode: the event loop and the
# thread pool, each with WebSocket handlers on green threads and on OS
# threads. The checks are in test/http_arena_client.py:
#
#   json     POST /json?k=K: every array reversed and rotated by K, values
#            kept with their types (2^53-1, 0.1, 1.5e-7, escapes), 32 levels
#            of nesting, a 1 MiB body, three documents on one connection, 32
#            at once, and a 4xx for each malformed body.
#   echo-ws  a GET /ws without a handshake gets a 4xx (the server used to
#            close it without an answer); text, binary and back-to-back
#            messages echo; Ping gets Pong; Close gets Close(1000).
#   async    GET /delay/MS answers MS no sooner than MS ms; 32 overlapping
#            delays; ARENA_FANOUT (default 1000) concurrent /delay/300 all
#            answered within 5 s, which only parked handlers manage.
#
# Standalone (not a dune test), like test_ws_frame_limits.sh:
#   bash test/test_http_arena.sh
#   ARENA_MODES="evloop" ARENA_FANOUT=4000 bash test/test_http_arena.sh
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
MODES=${ARENA_MODES:-"evloop pool evloop-os pool-os"}
FANOUT=${ARENA_FANOUT:-1000}
WORK="$(mktemp -d "${TMPDIR:-/tmp}/march_http_arena.XXXXXX")"
BIN="$WORK/http_arena"
ulimit -c 0 2>/dev/null || true
# The fan-out holds FANOUT descriptors in the client and as many in the server.
ulimit -n "$(ulimit -Hn)" 2>/dev/null || true

SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill -9 "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

echo "=== Compiling examples/http_arena.march ==="
"$MARCH_BIN" --compile "$HERE/../examples/http_arena.march" -o "$BIN" >/dev/null

STATUS=0
for mode in $MODES; do
  case "$mode" in
    evloop)    ENVS="MARCH_HTTP_EVLOOP=1" ;;
    pool)      ENVS="MARCH_HTTP_EVLOOP=0" ;;
    evloop-os) ENVS="MARCH_HTTP_EVLOOP=1 MARCH_WS_OS_THREADS=1" ;;
    pool-os)   ENVS="MARCH_HTTP_EVLOOP=0 MARCH_WS_OS_THREADS=1" ;;
    *) echo "unknown mode $mode"; exit 2 ;;
  esac
  PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
  echo "=== Mode $mode ($ENVS) on :$PORT ==="
  env $ENVS PORT="$PORT" "$BIN" >"$WORK/server-$mode.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 40); do
    if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/delay/0"; then break; fi
    sleep 0.25
  done
  if ! python3 -I "$HERE/http_arena_client.py" "$PORT" "$FANOUT"; then
    STATUS=1
    echo "--- server log ($mode) ---"
    tail -20 "$WORK/server-$mode.log"
  fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    echo "FAIL [$mode]: the server exited"
    tail -20 "$WORK/server-$mode.log"
    STATUS=1
  fi
  kill -9 "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=""
done
exit $STATUS
