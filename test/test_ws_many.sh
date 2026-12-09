#!/bin/bash
# test/test_ws_many.sh [N]
#
# Many concurrent WebSockets on one server.  Each upgraded WebSocket handler
# runs on a green thread (march_sched_spawn), so the server is not capped by
# the OS thread limit: on macOS one OS thread per connection stopped at 9187
# (kern.num_taskthreads 9216) and cost ~90-215 KB RSS each.
#
# Phase 1 (scale): open N WebSockets (default 12000) at once, one echo on each.
#   Asserts ok == N and server RSS / N < 48 KB.
# Phase 2 (panic isolation): 100 normal WebSockets + one whose handler panics
#   after its first frame.  Asserts all 100 still echo, the server lives, and
#   the panicked connection is closed (EOF).
#
# MARCH_WS_OS_THREADS=1 is passed through to the server (the old OS-thread
# path).  There only ok == N is asserted: that path costs ~130 KB RSS per
# connection, and a handler panic there still exits the whole process (no
# green thread, so no crash_jmp to catch it); phase 2 then only reports.
# Standalone (not a dune test), like test_ws_disconnect.sh:
#   bash test/test_ws_many.sh 12000
#   MARCH_WS_OS_THREADS=1 bash test/test_ws_many.sh 2000
set -u

N="${1:-12000}"
HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ws_many.XXXXXX")"
BIN="$TMP/ws_green_echo"
LOG="$TMP/server.log"
ulimit -c 0 2>/dev/null || true
ulimit -n 1048576 2>/dev/null || ulimit -n "$(ulimit -Hn)" 2>/dev/null || true

echo "=== Compiling ws_green_echo ==="
"$MARCH_BIN" --compile "$HERE/native/ws_green_echo.march" -o "$BIN" || { echo "FAIL: compile"; exit 1; }

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')

SERVER_PID=""
start_server() {
  WS_PORT="$PORT" "$BIN" >>"$LOG" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 80); do
    if curl -s -m 1 -o /dev/null "http://127.0.0.1:$PORT/"; then return 0; fi
    sleep 0.25
  done
  echo "FAIL: server did not come up"; tail -20 "$LOG"; return 1
}
stop_server() {
  [ -n "$SERVER_PID" ] && kill -9 "$SERVER_PID" 2>/dev/null
  wait "$SERVER_PID" 2>/dev/null
  SERVER_PID=""
}
cleanup() { stop_server; rm -rf "$TMP"; }
trap cleanup EXIT

FAILED=0

echo "=== Phase 1: $N concurrent WebSockets (MARCH_WS_OS_THREADS=${MARCH_WS_OS_THREADS:-unset}) ==="
start_server || exit 1
OUT=$(python3 "$HERE/ws_many_client.py" scale "$PORT" "$N" "$SERVER_PID")
echo "$OUT"
OK=$(echo "$OUT" | sed -n 's/.*ok=\([0-9]*\).*/\1/p' | tail -1)
RSS=$(echo "$OUT" | sed -n 's/.*rss_kb=\([0-9]*\).*/\1/p' | tail -1)
OK=${OK:-0}; RSS=${RSS:-0}
PER=$(( RSS / N ))
echo "ok=$OK/$N rss_kb=$RSS rss_kb_per_conn=$PER"
if [ "$OK" -ne "$N" ]; then
  echo "FAIL: only $OK of $N WebSockets echoed"; FAILED=1
fi
OS_THREADS=0
[ "${MARCH_WS_OS_THREADS:-}" = "1" ] && OS_THREADS=1
if [ "$PER" -ge 48 ] && [ "$OS_THREADS" -eq 0 ]; then
  echo "FAIL: $PER KB RSS per connection (limit 48)"; FAILED=1
fi
if ! kill -0 "$SERVER_PID" 2>/dev/null; then
  echo "FAIL: server died during phase 1"; tail -20 "$LOG"; FAILED=1
fi
stop_server

echo "=== Phase 2: panic isolation (100 normal + 1 panicking handler) ==="
start_server || exit 1
OUT=$(SRC_BASE=40000 python3 "$HERE/ws_many_client.py" panic "$PORT" 100 "$SERVER_PID")
echo "$OUT"
OK=$(echo "$OUT" | sed -n 's/.*ok=\([0-9]*\).*/\1/p' | tail -1)
ALIVE=$(echo "$OUT" | sed -n 's/.*alive=\([0-9]*\).*/\1/p' | tail -1)
CLOSED=$(echo "$OUT" | sed -n 's/.*closed=\([0-9]*\).*/\1/p' | tail -1)
if [ "${OK:-0}" -ne 100 ] || [ "${ALIVE:-0}" -ne 1 ] || [ "${CLOSED:-0}" -ne 1 ]; then
  if [ "$OS_THREADS" -eq 1 ]; then
    echo "NOTE: OS-thread path: a handler panic exits the process (ok=${OK:-0}/100 alive=${ALIVE:-0}); not asserted"
  else
    echo "FAIL: after a handler panic, ok=${OK:-0}/100 alive=${ALIVE:-0} panicked-conn-closed=${CLOSED:-0}"
    echo "--- server log (tail) ---"; tail -10 "$LOG"
    FAILED=1
  fi
fi
stop_server

if [ "$FAILED" -ne 0 ]; then echo "=== FAILED ==="; exit 1; fi
if [ "$OS_THREADS" -eq 1 ]; then
  echo "PASS (OS-thread path): $N WebSockets echoed at $PER KB/conn"
else
  echo "PASS: $N WebSockets echoed at $PER KB/conn; a panicking handler left the other 100 and the server running"
fi
