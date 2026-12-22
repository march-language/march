#!/bin/bash
# test/test_h2_floods.sh
#
# Attack a compiled HTTP/2 server with each flood in the plan's security
# table (specs/plans/http2-http3-udp-plan.md): rapid reset, CONTINUATION,
# HPACK bomb, control-frame floods, clients that never read, and stalls.
# test/h2_floods_client.py sends them over raw sockets and checks the
# server's answer, its peak memory, and that it still serves.
#
# Standalone (not a dune test); CI's h2spec job runs it.
#   bash test/test_h2_floods.sh
#   MARCH_RUNTIME_DIR=DIR bash test/test_h2_floods.sh    # another runtime
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="${MARCH_BIN:-$HERE/../_build/default/bin/main.exe}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/march_h2_floods.XXXXXX")"
SERVER_PID=""
cleanup() {
  [ -n "$SERVER_PID" ] && kill -9 "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# This checkout's runtime/, not dune's staged copy (see scripts/h2spec.sh).
MARCH_RUNTIME_DIR="${MARCH_RUNTIME_DIR:-$HERE/../runtime}" HOME="$WORK/home" \
  "$MARCH_BIN" --compile -o "$WORK/server" "$HERE/h2_floods_server.march" >"$WORK/compile.log" 2>&1 \
  || { cat "$WORK/compile.log"; exit 1; }
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
PORT="$PORT" "$WORK/server" >"$WORK/server.log" 2>&1 &
SERVER_PID=$!
for _ in $(seq 1 80); do
  python3 -c "import socket; socket.create_connection(('127.0.0.1', $PORT), 1)" 2>/dev/null && break
  sleep 0.1
done
status=0
python3 -I "$HERE/h2_floods_client.py" "$PORT" "$SERVER_PID" || status=1
if ! kill -0 "$SERVER_PID" 2>/dev/null; then echo "the server died"; status=1; fi
[ "$status" = 0 ] || { echo "--- server log ---"; tail -20 "$WORK/server.log"; }
exit "$status"
