#!/bin/bash
# test/test_ws_frame_limits.sh
#
# Regression test for two denial-of-service holes in march_ws_recv
# (runtime/march_http.c), against a compiled copy of examples/ws_echo.march:
#
#   1. A frame header was trusted for its size: the reader allocated the
#      whole declared payload (up to 16 MiB) before a byte of it arrived.
#      Twenty connections that each sent only a header claiming 16 MiB made
#      the server allocate 320 MiB.  Now a payload above 64 KiB grows its
#      buffer as data arrives.  Checked with MARCH_STRING_STATS's
#      peak_live_bytes (counts string allocations, unlike RSS it does not see
#      or depend on untouched pages).
#   2. A frame that started arriving and then stalled held its reader for
#      ever: no deadline applied once a frame had begun.  Now a frame that
#      goes MARCH_WS_FRAME_TIMEOUT_MS (30 s by default; 1 s here) without a
#      byte is abandoned and recv reports Close(1001, "going away"), which
#      ws_echo answers by closing.
#
# Also: a control frame (Ping) declaring more than 125 bytes is refused
# (RFC 6455 5.5), and a 200 KB masked text frame, which takes the growing
# buffer path, still echoes intact.
#
# WS_INTERP=1 runs the same client checks against the interpreter (whose
# reader, lib/eval/eval_net.ml, has the same limits); the allocation-peak
# check is compiled-only.
#
# Standalone (not a dune test), like test_ws_disconnect.sh:
#   bash test/test_ws_frame_limits.sh
#   WS_INTERP=1 bash test/test_ws_frame_limits.sh
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
WORK="$(mktemp -d "${TMPDIR:-/tmp}/march_ws_frame_limits.XXXXXX")"
PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')"
BIN="$WORK/ws_echo"
LOG="$WORK/server.log"
ulimit -c 0 2>/dev/null || true

sed "s/9877/$PORT/g" "$HERE/../examples/ws_echo.march" > "$WORK/ws_echo.march"
if [ -n "$WS_INTERP" ]; then
  echo "=== Interpreting WebSocket echo server (port $PORT) ==="
  MARCH_WS_FRAME_TIMEOUT_MS=1000 "$MARCH_BIN" "$WORK/ws_echo.march" >"$LOG" 2>&1 &
else
  echo "=== Compiling WebSocket echo server (port $PORT) ==="
  "$MARCH_BIN" --compile "$WORK/ws_echo.march" -o "$BIN" >/dev/null
  MARCH_STRING_STATS=1 MARCH_WS_FRAME_TIMEOUT_MS=1000 "$BIN" >"$LOG" 2>&1 &
fi
SERVER_PID=$!
cleanup() {
  kill -9 "$SERVER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

for _ in $(seq 1 40); do
  if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/"; then break; fi
  sleep 0.25
done

python3 - "$PORT" <<'PY'
import os, socket, struct, sys, time
port = int(sys.argv[1])
fails = []

def connect():
    s = socket.create_connection(("127.0.0.1", port), timeout=5)
    s.sendall((
        "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n"
        "Upgrade: websocket\r\nConnection: Upgrade\r\n"
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
        "Sec-WebSocket-Version: 13\r\n\r\n" % port).encode())
    resp = b""
    while b"\r\n\r\n" not in resp:
        chunk = s.recv(4096)
        if not chunk: raise RuntimeError("closed during upgrade")
        resp += chunk
    if b" 101 " not in resp.split(b"\r\n")[0]:
        raise RuntimeError("no 101: %r" % resp[:80])
    return s

def header(opcode, n, fin=True):
    b0 = (0x80 if fin else 0) | opcode
    if n < 126:   return bytes([b0, 0x80 | n])
    if n < 65536: return bytes([b0, 0x80 | 126]) + struct.pack(">H", n)
    return bytes([b0, 0x80 | 127]) + struct.pack(">Q", n)

def masked(opcode, payload):
    key = os.urandom(4)
    return header(opcode, len(payload)) + key + bytes(b ^ key[i % 4] for i, b in enumerate(payload))

def read_exact(s, n):
    out = b""
    while len(out) < n:
        chunk = s.recv(n - len(out))
        if not chunk: raise RuntimeError("closed after %d of %d bytes" % (len(out), n))
        out += chunk
    return out

def read_frame(s):
    b0, b1 = read_exact(s, 2)
    n = b1 & 0x7F
    if n == 126: n = struct.unpack(">H", read_exact(s, 2))[0]
    elif n == 127: n = struct.unpack(">Q", read_exact(s, 8))[0]
    return b0 & 0x0F, read_exact(s, n)

def closes_within(s, seconds):
    """True if the server sends a Close frame or EOF within `seconds`."""
    s.settimeout(seconds)
    try:
        data = s.recv(64)
        return data == b"" or (data[0] & 0x0F) == 0x8
    except socket.timeout:
        return False
    except OSError:
        return True

# 2. A stalled frame is abandoned after the idle limit (1 s here).
s = connect()
s.sendall(header(0x1, 10) + b"\0\0\0\0" + b"abc")   # 3 of 10 payload bytes
t0 = time.time()
if not closes_within(s, 6):
    fails.append("stalled mid-frame read never gave up (no close within 6 s)")
else:
    print("stall: closed after %.1fs" % (time.time() - t0))
s.close()

# A header that stalls (one byte of the extended length) is abandoned too.
s = connect()
s.sendall(bytes([0x81, 0x80 | 127, 0x00]))
if not closes_within(s, 6):
    fails.append("stalled frame header never gave up")
s.close()

# Control frame over 125 bytes: refused.
s = connect()
s.sendall(masked(0x9, b"p" * 200))
if not closes_within(s, 6):
    fails.append("200-byte Ping was not refused")
s.close()

# A 200 KB frame (growing-buffer path) still round-trips, masked.
s = connect()
big = bytes((i * 7) % 26 + 97 for i in range(200 * 1024))
s.sendall(masked(0x1, big))
s.settimeout(10)
op, payload = read_frame(s)
if op != 0x1 or payload != b"Echo: " + big:
    fails.append("200 KB echo mismatch (opcode %d, %d bytes)" % (op, len(payload)))
s.close()

# 1. Headers that claim 16 MiB, sent with no payload, allocate nothing big.
held = []
for _ in range(20):
    c = connect()
    c.sendall(header(0x1, 16 * 1024 * 1024) + b"\0\0\0\0" + b"x")
    held.append(c)
time.sleep(0.5)
for c in held: c.close()

if fails:
    for f in fails: print("FAIL:", f)
    sys.exit(1)
print("client checks passed")
PY

if [ -n "$WS_INTERP" ]; then
  kill -0 "$SERVER_PID" 2>/dev/null || { echo "FAIL: interpreted server died"; tail -20 "$LOG"; exit 1; }
  echo "PASS: frame size and stall limits hold (interpreter)"
  exit 0
fi

echo "=== Stopping server; reading its string allocation peak ==="
kill -TERM "$SERVER_PID"
for _ in $(seq 1 40); do
  kill -0 "$SERVER_PID" 2>/dev/null || break
  sleep 0.25
done
PEAK=$(awk '/march_string_stats peak_live_bytes/ {print $3}' "$LOG")
if [ -z "$PEAK" ]; then
  echo "FAIL: no march_string_stats in the server log:"; tail -20 "$LOG"; exit 1
fi
echo "peak_live_bytes=$PEAK"
# The 200 KB echo needs well under 1 MiB; twenty preallocated 16 MiB frames
# would be 320 MiB.
if [ "$PEAK" -gt $((32 * 1024 * 1024)) ]; then
  echo "FAIL: server allocated $PEAK bytes of strings for frames it never received"
  exit 1
fi
echo "PASS: frame size and stall limits hold"
