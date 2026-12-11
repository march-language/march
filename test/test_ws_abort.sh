#!/bin/bash
# test/test_ws_abort.sh
#
# WebSocket.abort (runtime/march_http.c, march_ws_abort) against
# test/native/ws_abort.march:
#
#   (a) An idle socket whose handler is blocked in recv: abort (called from
#       an HTTP request, i.e. another task) returns true at once, a second
#       abort returns false, send_queued afterwards returns false; the peer
#       gets Close(1013, "send queue full") and then EOF; the handler's recv
#       returned (Close 1001) within 1 s.
#   (b) A socket whose peer never reads, its send queue full (send_queued
#       refused): abort returns in under 100 ms (never parks), the handler's
#       recv returns within 1 s, and the peer's stream ends (EOF or reset)
#       once it reads.
#   (c) 40 sockets, each aborted by 8 tasks at once, half of them while the
#       client closes the connection at the same moment: exactly one abort
#       wins on every socket the client kept, at most one on the others, and
#       the server survives.
#   (e) A close code computed at run time (the refinement cannot reject it):
#       a reserved 1005 reaches the peer as 1011, an application 4000 as is.
#   (f) WebSocket.close and abort with a 200-byte reason (a 2-byte UTF-8
#       character across byte 123) and a run-time 1005: the Close payload
#       is at most 125 bytes, the code 1011, the reason its first 122 bytes
#       (cut before the character, never through it).
#   (d) Afterwards 40 new /echo WebSockets (reusing the aborted descriptors'
#       numbers) all echo: an abort's fd-wait cancel does not outlive its
#       connection.
#
# Each server mode runs every case: the event loop and the thread pool, each
# with green-thread handlers and with MARCH_WS_OS_THREADS=1 (OS-thread
# handlers), as test_wss_sendq.sh does.
#
# Standalone (not a dune test), like test_ws_sendq.sh:
#   bash test/test_ws_abort.sh
#   WSA_MODES="evloop" bash test/test_ws_abort.sh                  # one mode
#   WSA_BIN=/path/to/prebuilt/server bash test/test_ws_abort.sh   # e.g. a TSan build
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
PORT=${WSA_PORT:-9895}
MODES=${WSA_MODES:-"evloop pool evloop-os pool-os"}
TMP="$(mktemp -d "${TMPDIR:-/tmp}/march_ws_abort.XXXXXX")"
BIN="$TMP/ws_abort"
ulimit -c 0 2>/dev/null || true
ulimit -n 4096 2>/dev/null || true

if [ -n "$WSA_BIN" ]; then
  BIN="$WSA_BIN"
else
  echo "=== Compiling test/native/ws_abort.march ==="
  "$MARCH_BIN" --compile "$HERE/native/ws_abort.march" -o "$BIN"
fi

cleanup() {
  if [ -n "$SERVER_PID" ]; then kill -9 "$SERVER_PID" 2>/dev/null || true; fi
  if [ -n "$WSA_LOG" ]; then cat "$TMP"/server-*.log > "$WSA_LOG" 2>/dev/null; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

FAILED=0
for mode in $MODES; do
  case "$mode" in
    evloop)    ENVS="MARCH_HTTP_EVLOOP=1" ;;
    pool)      ENVS="MARCH_HTTP_EVLOOP=0" ;;
    evloop-os) ENVS="MARCH_HTTP_EVLOOP=1 MARCH_WS_OS_THREADS=1" ;;
    pool-os)   ENVS="MARCH_HTTP_EVLOOP=0 MARCH_WS_OS_THREADS=1" ;;
    *) echo "unknown mode $mode"; exit 2 ;;
  esac
  echo "=== Mode $mode ($ENVS): starting server on :$PORT ==="
  env $ENVS WSA_PORT=$PORT "$BIN" >"$TMP/server-$mode.log" 2>&1 &
  SERVER_PID=$!
  disown "$SERVER_PID" 2>/dev/null || true

  for _ in $(seq 1 40); do
    if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/"; then break; fi
    sleep 0.25
  done

  set +e
  python3 - "$PORT" "$mode" <<'PY'
import base64, os, socket, struct, sys, threading, time, urllib.request

port, mode = int(sys.argv[1]), sys.argv[2]
FAIL = []

def connect(path, rcvbuf=None):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    if rcvbuf:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    s.connect(("127.0.0.1", port))
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
               f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        c = s.recv(4096)
        if not c: raise SystemExit("handshake: closed")
        buf += c
    head, rest = buf.split(b"\r\n\r\n", 1)
    if b" 101 " not in head.split(b"\r\n")[0]:
        raise SystemExit("handshake failed: " + head.decode(errors="replace"))
    return s, rest

class Reader:
    def __init__(self, s, rest): self.s, self.buf = s, bytearray(rest)
    def exact(self, n):
        while len(self.buf) < n:
            c = self.s.recv(1 << 16)
            if not c: raise EOFError("closed")
            self.buf += c
        out = bytes(self.buf[:n]); del self.buf[:n]
        return out
    def frame(self):
        b0, b1 = self.exact(2)
        n = b1 & 0x7F
        if n == 126: n = struct.unpack(">H", self.exact(2))[0]
        elif n == 127: n = struct.unpack(">Q", self.exact(8))[0]
        return b0 & 0x0F, self.exact(n)

def masked(opcode, payload):
    m = os.urandom(4)
    return bytes([0x80 | opcode, 0x80 | len(payload)]) + m + bytes(b ^ m[i % 4] for i, b in enumerate(payload))

def get(path):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=60) as r:
        return r.read().decode()

def kv(s):
    return dict(p.split("=", 1) for p in s.split())

def open_ws(rcvbuf=None):
    s, rest = connect("/ws", rcvbuf)
    r = Reader(s, rest)
    s.settimeout(10)
    op, p = r.frame()
    assert op == 1 and p.startswith(b"id:"), p
    return s, r, p[3:].decode()

def wait_ended(i, limit=1.0):
    t0 = time.time()
    while time.time() - t0 < limit:
        d = kv(get(f"/ended?{i}"))
        if d["ended"] == "1":
            return time.time() - t0, d["code"]
        time.sleep(0.02)
    return None, None

# ── (a) idle socket ──────────────────────────────────────────────────────
s, r, i = open_ws()
d = kv(get(f"/abort?{i}"))
if (d["first"], d["second"], d["sent"]) != ("true", "false", "false") or int(d["ms"]) >= 100:
    FAIL.append(f"(a) abort results {d}")
t, code = wait_ended(i)
if t is None:
    FAIL.append("(a) the handler's recv did not return within 1 s of abort")
try:
    op, p = r.frame()
    close = (struct.unpack(">H", p[:2])[0], p[2:].decode()) if op == 8 else (op, p[:40])
except Exception as e:
    close = repr(e)
if close != (1013, "send queue full"):
    FAIL.append(f"(a) peer got {close!r}, want Close(1013, 'send queue full')")
try:
    rest = s.recv(100)
    eof = rest == b""
except ConnectionError:
    eof = True
if not eof:
    FAIL.append(f"(a) stream did not end after the Close frame: {rest[:40]!r}")
s.close()
print(f"(a) {d}; handler recv returned {t and round(t, 3)} s later with code {code}; peer got {close}")

# ── (b) non-reading socket with a full queue ────────────────────────────
s, r, i = open_ws(rcvbuf=4096)
f = kv(get(f"/fill?{i}"))
d = kv(get(f"/abort?{i}"))
if d["first"] != "true" or int(d["ms"]) >= 100:
    FAIL.append(f"(b) abort on a full queue: {d}")
if int(f["accepted"]) <= 0 or int(f["accepted"]) >= 5000:
    FAIL.append(f"(b) fill: {f} (the queue cap was never reached)")
t, code = wait_ended(i)
if t is None:
    FAIL.append("(b) the handler's recv did not return within 1 s of abort")
ended = False
s.settimeout(10)
try:
    while True:
        c = s.recv(1 << 20)
        if not c:
            ended = True
            break
except ConnectionError:
    ended = True
except socket.timeout:
    pass
if not ended:
    FAIL.append("(b) the aborted peer's stream did not end once read")
s.close()
print(f"(b) fill {f}; {d}; handler recv returned {t and round(t, 3)} s later; stream ended: {ended}")

# ── (c) concurrent aborts, half racing the client's own close ────────────
conns = [open_ws() for _ in range(40)]
results = [None] * 40
def race(k):
    s, r, i = conns[k]
    if k % 2 == 1:
        s.sendall(masked(8, struct.pack(">H", 1000)))
        s.close()
    try:
        results[k] = int(kv(get(f"/race?{i}"))["won"])
    except Exception as e:
        results[k] = repr(e)
ts = [threading.Thread(target=race, args=(k,)) for k in range(40)]
for t in ts: t.start()
for t in ts: t.join(60)
kept = [results[k] for k in range(0, 40, 2)]
closed = [results[k] for k in range(1, 40, 2)]
if any(x != 1 for x in kept):
    FAIL.append(f"(c) sockets the client kept: wins per socket {kept}, want 1 each")
if any(not isinstance(x, int) or x > 1 for x in closed):
    FAIL.append(f"(c) sockets closed by the client meanwhile: wins {closed}, want 0 or 1 (or no socket)")
for k in range(0, 40, 2):
    conns[k][0].close()
try:
    alive = get("/") == "ok"
except Exception:
    alive = False
if not alive:
    FAIL.append("(c) server died")
print(f"(c) kept sockets won {sorted(set(map(str, kept)))}, closing sockets won {sorted(set(map(str, closed)))}; server alive: {alive}")

# ── (f) Close frames stay within RFC 6455: payload <= 125, valid UTF-8 ──
for path in ("/closelong", "/abortlong"):
    s, r, i = open_ws()
    d = kv(get(f"{path}?{i}"))
    try:
        op, p = r.frame()
    except Exception as e:
        op, p = None, repr(e).encode()
    ok = op == 8 and len(p) <= 125
    if ok:
        code = struct.unpack(">H", p[:2])[0]
        try:
            reason = p[2:].decode("utf-8")
        except UnicodeDecodeError:
            reason = None
        ok = code == 1011 and reason == "a" * 122
    if not ok:
        FAIL.append(f"(f) {path}: {d}, peer got opcode {op} payload {len(p)} bytes {p[:8]!r}..{p[-8:]!r}")
    print(f"(f) {path}: {d}; Close payload {len(p)} bytes, ok: {ok}")
    s.close()

# ── (e) the runtime's close-code backstop ───────────────────────────────
for path, want in (("/abort1005", (1011, "reserved")), ("/abort4000", (4000, "app"))):
    s, r, i = open_ws()
    d = kv(get(f"{path}?{i}"))
    try:
        op, p = r.frame()
        got = (struct.unpack(">H", p[:2])[0], p[2:].decode()) if op == 8 else (op, p[:40])
    except Exception as e:
        got = repr(e)
    if d.get("first") != "true" or got != want:
        FAIL.append(f"(e) {path}: {d}, peer got {got!r}, want Close{want}")
    s.close()
    print(f"(e) {path}: {d}; peer got {got}")

# ── (d) reused descriptor numbers work ──────────────────────────────────
time.sleep(0.5)
ok = 0
for k in range(40):
    try:
        s, rest = connect("/echo")
        s.settimeout(5)
        rd = Reader(s, rest)
        msg = f"echo {k}".encode()
        s.sendall(masked(1, msg))
        op, p = rd.frame()
        if op == 1 and p == msg:
            ok += 1
        s.close()
    except Exception as e:
        FAIL.append(f"(d) echo {k}: {e!r}")
        break
if ok != 40:
    FAIL.append(f"(d) {ok}/40 echoes after the aborts")
print(f"(d) {ok}/40 new WebSockets echo after the aborts")

if FAIL:
    for f in FAIL: print(f"FAIL [{mode}]:", f)
    sys.exit(1)
PY
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    echo "--- server log ($mode) ---"; tail -20 "$TMP/server-$mode.log"
    FAILED=1
  fi
  kill -9 "$SERVER_PID" 2>/dev/null || true
  SERVER_PID=
  sleep 0.2
done

if [ $FAILED -ne 0 ]; then echo "FAIL: test_ws_abort"; exit 1; fi
echo "PASS: test_ws_abort"
