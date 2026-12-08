#!/bin/bash
# test/test_ws_sendq.sh
#
# The per-socket FIFO send queue (runtime/march_http.c, ws_sendq_t) and
# WebSocket.send_queued, against test/native/ws_sendq.march:
#
#   (a) 50 reading clients and 1 client that never reads: a 200-round
#       broadcast of a 4 KB frame with send_queued reaches every reader in
#       full and in order, takes under 2 s, and no send to a reader returns
#       false (a slow peer never parks the broadcaster).
#   (b) send_queued to the non-reading socket returns false once about
#       1 MiB (MARCH_WS_SENDQ_MAX) is queued, and getting there never parks.
#   (c) frames sent alternately with send_frame and send_queued on one
#       socket arrive in call order (each carries its sequence number).
#   (d) 8 tasks send to every socket at once (send_queued, some send_frame)
#       while half the clients and the slow one disconnect under them: the
#       server survives, and each surviving reader sees every task's frames
#       in that task's call order. Run it against a MARCH_SANITIZE=thread
#       build (WSQ_BIN, WSQ_LOG) to race-check the queue.
#
# Standalone (not a dune test), like test_ws_disconnect.sh:
#   bash test/test_ws_sendq.sh
#   WSQ_BIN=/path/to/prebuilt/server bash test/test_ws_sendq.sh   # e.g. a TSan build
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
PORT=${WSQ_PORT:-9894}
TMP="$(mktemp -d "${TMPDIR:-/tmp}/march_ws_sendq.XXXXXX")"
BIN="$TMP/ws_sendq"
ulimit -c 0 2>/dev/null || true
ulimit -n 4096 2>/dev/null || true

if [ -n "$WSQ_BIN" ]; then
  BIN="$WSQ_BIN"           # a prebuilt server, e.g. a MARCH_SANITIZE=thread build
else
  echo "=== Compiling test/native/ws_sendq.march ==="
  "$MARCH_BIN" --compile "$HERE/native/ws_sendq.march" -o "$BIN"
fi

echo "=== Starting server on :$PORT ==="
WSQ_PORT=$PORT "$BIN" >"$TMP/server.log" 2>&1 &
SERVER_PID=$!
disown "$SERVER_PID" 2>/dev/null || true   # no "Killed" job notice at cleanup

cleanup() {
  kill -9 "$SERVER_PID" 2>/dev/null || true
  if [ -n "$WSQ_LOG" ]; then cp "$TMP/server.log" "$WSQ_LOG"; fi   # keep the server output (sanitizer reports)
  rm -rf "$TMP"
}
trap cleanup EXIT

for _ in $(seq 1 40); do
  if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/"; then break; fi
  sleep 0.25
done

set +e
python3 - "$PORT" <<'PY'
import base64, os, socket, struct, sys, threading, time, urllib.request

port = int(sys.argv[1])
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

def get(path):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=60) as r:
        return r.read().decode()

def kv(s):
    return dict(p.split("=", 1) for p in s.split())

# ── (c) order across send_frame / send_queued ────────────────────────────
s, rest = connect("/order", rcvbuf=8192)
time.sleep(0.5)            # let the server's queue and the kernel buffers fill
r = Reader(s, rest)
s.settimeout(20)
for i in range(300):
    try:
        op, p = r.frame()
    except Exception as e:
        FAIL.append(f"(c) frame {i}: {e}"); break
    if op != 1:
        FAIL.append(f"(c) frame {i}: opcode {op} payload {p[:40]!r}"); break
    seq, _, pad = p.partition(b":")
    want = (i * 7919) % 70000
    if int(seq) != i or len(pad) != want:
        FAIL.append(f"(c) frame {i}: got seq {seq!r} with {len(pad)} pad bytes, want {want}")
        break
else:
    print("(c) 300 frames in call order across send_frame/send_queued: OK")
s.close()

# ── (a) broadcast to 50 readers + 1 non-reader ──────────────────────────
N, ROUNDS = 50, 200
slow, _ = connect("/slow", rcvbuf=4096)      # never read from
results = [None] * N
socks = []
for k in range(N):
    socks.append(connect("/push"))
time.sleep(0.3)                              # every handler registered

def read_all(k):
    s, rest = socks[k]
    s.settimeout(30)
    r = Reader(s, rest)
    try:
        for i in range(ROUNDS):
            op, p = r.frame()
            seq, _, pad = p.partition(b":")
            if op != 1 or int(seq) != i or len(pad) != 4090:
                results[k] = f"frame {i}: op={op} seq={seq[:10]!r} len={len(pad)}"
                return
        results[k] = "ok"
    except Exception as e:
        results[k] = f"error after partial read: {e}"

threads = [threading.Thread(target=read_all, args=(k,)) for k in range(N)]
for t in threads: t.start()
go = kv(get("/go"))
for t in threads: t.join(40)
print("(a) /go:", go)
bad = [(k, v) for k, v in enumerate(results) if v != "ok"]
if int(go["clients"]) != N:
    FAIL.append(f"(a) server saw {go['clients']} clients, want {N}")
if bad:
    FAIL.append(f"(a) {len(bad)} readers incomplete, e.g. {bad[:3]}")
if int(go["fails"]) != 0:
    FAIL.append(f"(a) {go['fails']} send_queued calls to READING clients returned false")
if int(go["ms"]) >= 2000:
    FAIL.append(f"(a) broadcast took {go['ms']} ms (want < 2000)")
if not bad:
    print(f"(a) all {N} readers got {ROUNDS} frames in order; broadcast {go['ms']} ms")

# ── (b) the cap on the non-reading socket ────────────────────────────────
fill = kv(get("/fill"))
print("(b) /fill:", fill)
accepted = int(go["slow_ok"]) + int(fill["accepted"])
bytes_ok = accepted * 4100
if int(fill["accepted"]) >= 5000:
    FAIL.append("(b) send_queued to the non-reading socket never returned false")
elif bytes_ok < 1048576:
    FAIL.append(f"(b) refused after only {bytes_ok} bytes (< 1 MiB queued)")
elif bytes_ok > 1048576 + 6 * 1048576:
    FAIL.append(f"(b) accepted {bytes_ok} bytes: far more than 1 MiB + kernel buffers")
if int(fill["ms"]) >= 1000:
    FAIL.append(f"(b) filling the queue took {fill['ms']} ms: send_queued parked?")
if not any(f.startswith("(b)") for f in FAIL):
    print(f"(b) non-reading socket refused after {accepted} frames (~{bytes_ok // 1024} KiB): OK")

# ── (d) 8 tasks sending at once while clients disconnect under them ─────
# Readers 0-24 and the slow client vanish 50 ms into the storm (their
# queues, flushers and waiting send_frames are torn down mid-flight);
# readers 25-49 keep reading and must see each task's frames in its call
# order, uncorrupted.
def storm_read(k):
    s, _ = socks[k]
    r = Reader(s, b"")
    s.settimeout(3)
    last = {}
    got = 0
    try:
        while True:
            try:
                op, p = r.frame()
            except (socket.timeout, TimeoutError):
                break
            t, rr, pad = p.split(b":", 2)
            t, rr = int(t[1:]), int(rr)
            if op != 1 or len(pad) != 1000 + rr * 37 or rr <= last.get(t, -1):
                results[k] = f"task {t} frame {rr} after {last.get(t)} (op {op}, {len(pad)} pad)"
                return
            last[t] = rr
            got += 1
        results[k] = got
    except Exception as e:
        results[k] = f"error: {e}"

results = [None] * N
readers = [threading.Thread(target=storm_read, args=(k,)) for k in range(N // 2, N)]
for t in readers: t.start()
def vanish():
    time.sleep(0.05)
    for s, _ in socks[:N // 2] + [(slow, b"")]:
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
        s.close()
killer = threading.Thread(target=vanish); killer.start()
storm = kv(get("/storm"))
killer.join()
for t in readers: t.join(30)
print("(d) /storm:", storm)
bad = [(k, results[k]) for k in range(N // 2, N) if not isinstance(results[k], int)]
if bad:
    FAIL.append(f"(d) {len(bad)} surviving readers saw frames out of order, e.g. {bad[:3]}")
else:
    counts = [results[k] for k in range(N // 2, N)]
    print(f"(d) {len(counts)} surviving readers: per-task order kept; frames each min {min(counts)} max {max(counts)} of 800")
if get("/") != "ok":
    FAIL.append("(d) server not serving after the storm")

for s, _ in socks[N // 2:]: s.close()
if FAIL:
    for f in FAIL: print("FAIL:", f)
    sys.exit(1)
PY
RC=$?
set -e

if ! kill -0 "$SERVER_PID" 2>/dev/null; then
  echo "FAIL: server died"; tail -20 "$TMP/server.log"; exit 1
fi
if [ $RC -ne 0 ]; then
  echo "--- server log ---"; tail -20 "$TMP/server.log"
  exit 1
fi
echo "PASS: test_ws_sendq"
