#!/bin/bash
# test/test_wss_sendq.sh
#
# wss:// (TLS) WebSockets go through the same per-socket send queue as plain
# ws:// (runtime/march_http.c, ws_sendq_t), against test/native/wss_sendq.march:
#
#   (1) No stall: a client that never reads. send_queued in a loop never
#       takes 50 ms or more for one call and is refused once the queue cap
#       (MARCH_WS_SENDQ_MAX, default 1 MiB) is reached; abort then returns at
#       once, the handler's recv returns within 1 s and the stream ends.
#   (2) Order under many senders: 8 tasks and the handler call send_queued
#       and send_frame at once on one socket; the client reads all 900
#       frames, each intact (a valid TLS stream) and in each sender's call
#       order, none refused.
#   (3) abort on an empty queue sends Close(code, reason) over wss://, then
#       the stream ends.
#   (4) Echo: text (small and 100 KB), Ping answered with Pong, and a Close
#       answered with a Close, all through the queue.
#   (5) Teardown with a full queue: a client that never read fills the queue
#       (a flusher parked on the socket), then disconnects; the handler's
#       recv returns within 2 s and the server goes on serving wss://.
#   (6) Nothing after a cut: a client that never read fills the queue, then
#       sends a Close (it can still write), so the handler returns and the
#       server tears the socket down with records dropped or cut. The client
#       then reads the raw TCP stream to its end and decrypts it: it must be
#       a valid prefix of the TLS stream (frames, then at most a cut record).
#       This catches a record sent after a gap at a record boundary (it
#       fails to decrypt); bytes appended INSIDE a cut record (an alert
#       after half a record) cannot be told apart on the wire, so that case
#       is guarded by the runtime's mute flag, not by this test.
#
# Each server mode runs every case: the event loop and the thread pool, each
# with green-thread handlers and with MARCH_WS_OS_THREADS=1 (OS-thread
# handlers, whose send_frame waits on the queue's condition variable).
#
# Needs python3 (ssl module) and the openssl CLI (a throwaway self-signed
# certificate). Standalone (not a dune test), like test_ws_abort.sh:
#   bash test/test_wss_sendq.sh
#   WSQ_BIN=/path/to/prebuilt/server WSQ_LOG=out.log bash test/test_wss_sendq.sh   # e.g. a TSan build
#   WSQ_MODES="evloop" bash test/test_wss_sendq.sh                 # one mode
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
PORT=${WSQ_PORT:-9896}
MODES=${WSQ_MODES:-"evloop pool evloop-os pool-os"}
TMP="$(mktemp -d "${TMPDIR:-/tmp}/march_wss_sendq.XXXXXX")"
BIN="$TMP/wss_sendq"
ulimit -c 0 2>/dev/null || true
ulimit -n 4096 2>/dev/null || true

SERVER_PID=
cleanup() {
  if [ -n "$SERVER_PID" ]; then kill -9 "$SERVER_PID" 2>/dev/null || true; fi
  if [ -n "$WSQ_LOG" ]; then cat "$TMP"/server-*.log > "$WSQ_LOG" 2>/dev/null; fi   # sanitizer reports
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "=== Making a throwaway certificate ==="
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
  -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -days 2 -subj /CN=localhost \
  -addext "subjectAltName=DNS:localhost,IP:127.0.0.1" >/dev/null 2>&1

if [ -n "$WSQ_BIN" ]; then
  BIN="$WSQ_BIN"
else
  echo "=== Compiling test/native/wss_sendq.march ==="
  "$MARCH_BIN" --compile "$HERE/native/wss_sendq.march" -o "$BIN"
fi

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
  env $ENVS WSQ_PORT=$PORT WSQ_CERT="$TMP/cert.pem" WSQ_KEY="$TMP/key.pem" \
    "$BIN" >"$TMP/server-$mode.log" 2>&1 &
  SERVER_PID=$!
  disown "$SERVER_PID" 2>/dev/null || true

  for _ in $(seq 1 40); do
    if curl -sk -m 2 -o /dev/null "https://127.0.0.1:$PORT/"; then break; fi
    sleep 0.25
  done

  set +e
  python3 - "$PORT" "$mode" <<'PY'
import base64, os, socket, ssl, struct, sys, time, urllib.request

port, mode = int(sys.argv[1]), sys.argv[2]
FAIL = []

CTX = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
CTX.check_hostname = False
CTX.verify_mode = ssl.CERT_NONE

def connect(path, rcvbuf=None):
    raw = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    if rcvbuf:
        raw.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, rcvbuf)
    raw.settimeout(10)
    raw.connect(("127.0.0.1", port))
    s = CTX.wrap_socket(raw, server_hostname="localhost")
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
    n = len(payload)
    if n < 126: hdr = bytes([0x80 | opcode, 0x80 | n])
    elif n < 65536: hdr = bytes([0x80 | opcode, 0x80 | 126]) + struct.pack(">H", n)
    else: hdr = bytes([0x80 | opcode, 0x80 | 127]) + struct.pack(">Q", n)
    key = (m * (n // 4 + 1))[:n]
    return hdr + m + bytes(a ^ b for a, b in zip(payload, key))

def get(path, timeout=60):
    with urllib.request.urlopen(f"https://127.0.0.1:{port}{path}", timeout=timeout, context=CTX) as r:
        return r.read().decode()

def kv(s):
    return dict(p.split("=", 1) for p in s.split())

def open_ws(rcvbuf=None):
    s, rest = connect("/ws", rcvbuf)
    r = Reader(s, rest)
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

def stream_ends(s, limit=10):
    """True once the peer's stream ends (EOF, reset or a cut TLS stream)."""
    s.settimeout(limit)
    try:
        while True:
            if not s.recv(1 << 20):
                return True
    except (ConnectionError, ssl.SSLError, EOFError):
        return True
    except socket.timeout:
        return False

# ── (1) no stall: a client that never reads ──────────────────────────────
s, r, i = open_ws(rcvbuf=4096)
try:
    f = kv(get(f"/fill?{i}", timeout=20))
except Exception as e:
    f = None
    FAIL.append(f"(1) /fill did not return within 20 s ({e!r}): send_queued blocked on a peer that does not read")
if f is not None:
    if not (0 < int(f["accepted"]) < 5000):
        FAIL.append(f"(1) fill: {f} (send_queued never refused: no cap on wss://)")
    if int(f["max_ms"]) >= 50:
        FAIL.append(f"(1) fill: {f} (one send_queued call took >= 50 ms)")
    d = kv(get(f"/abort?{i}"))
    if (d["first"], d["second"], d["sent"]) != ("true", "false", "false") or int(d["ms"]) >= 100:
        FAIL.append(f"(1) abort on a full queue: {d}")
    t, code = wait_ended(i)
    if t is None:
        FAIL.append("(1) the handler's recv did not return within 1 s of abort")
    ended = stream_ends(s)
    if not ended:
        FAIL.append("(1) the aborted peer's stream did not end once read")
    print(f"(1) fill {f}; abort {d}; handler recv returned {t and round(t, 3)} s later; stream ended: {ended}")
s.close()

# ── (3) abort on an empty queue sends Close over wss:// ──────────────────
s, r, i = open_ws()
d = kv(get(f"/abort?{i}"))
if (d["first"], d["second"], d["sent"]) != ("true", "false", "false") or int(d["ms"]) >= 100:
    FAIL.append(f"(3) abort results {d}")
t, code = wait_ended(i)
if t is None:
    FAIL.append("(3) the handler's recv did not return within 1 s of abort")
try:
    op, p = r.frame()
    close = (struct.unpack(">H", p[:2])[0], p[2:].decode()) if op == 8 else (op, p[:40])
except Exception as e:
    close = repr(e)
if close != (1013, "send queue full"):
    FAIL.append(f"(3) peer got {close!r}, want Close(1013, 'send queue full')")
ended = stream_ends(s)
if not ended:
    FAIL.append("(3) stream did not end after the Close frame")
s.close()
print(f"(3) abort {d}; handler recv returned {t and round(t, 3)} s later; peer got {close}; stream ended: {ended}")

# ── (2) order under many senders ─────────────────────────────────────────
s, rest = connect("/order")
s.settimeout(30)
r = Reader(s, rest)
got, done, rerr = [], None, None
try:
    while True:
        op, p = r.frame()
        if p.startswith(b"done:"):
            done = p.decode(); break
        got.append((op, p))
except Exception as e:
    rerr = repr(e)
if done != "done:0":
    FAIL.append(f"(2) order: end frame {done!r} (want done:0, nothing refused); read error: {rerr}")
nxt, bad = {}, []
for op, p in got:
    try:
        tag, rr, pad = p.decode().split(":", 2)
        k, rr = int(tag[1:]), int(rr)
    except Exception:
        bad.append(f"malformed frame {p[:40]!r}"); continue
    want_pad = str((k + rr) % 10) * (200 + (rr * 97 + k * 31) % 900)
    if op != 1 or pad != want_pad:
        bad.append(f"T{k}:{rr} payload damaged")
    if rr != nxt.get(k, 0):
        bad.append(f"T{k}: got {rr}, want {nxt.get(k, 0)}")
    nxt[k] = rr + 1
if len(got) != 900 or bad or any(nxt.get(k) != 100 for k in range(9)):
    FAIL.append(f"(2) {len(got)}/900 frames; per-sender counts {nxt}; problems: {bad[:5]}")
try:
    s.sendall(masked(8, struct.pack(">H", 1000)))
except Exception:
    pass
s.close()
print(f"(2) {done}; {len(got)}/900 frames read, {len(bad)} problems")

# ── (4) echo, Ping/Pong and the Close reply ──────────────────────────────
s, rest = connect("/echo")
s.settimeout(10)
rd = Reader(s, rest)
big = (b"0123456789abcdef" * 6400)
res = []
try:
    s.sendall(masked(1, b"hello"))
    res.append(rd.frame() == (1, b"hello"))
    s.sendall(masked(1, big))
    res.append(rd.frame() == (1, big))
    s.sendall(masked(9, b""))
    res.append(rd.frame()[0] == 10)
    s.sendall(masked(8, struct.pack(">H", 1000)))
    op, p = rd.frame()
    res.append(op == 8 and struct.unpack(">H", p[:2])[0] == 1000 and p[2:] == b"bye")
except Exception as e:
    res.append(repr(e))
if res != [True, True, True, True]:
    FAIL.append(f"(4) echo / big echo / pong / close reply: {res}")
s.close()
print(f"(4) echo / 100 KB echo / pong / close reply: {res}")

# ── (5) teardown with a full queue and a parked flusher ──────────────────
s, r, i = open_ws(rcvbuf=4096)
try:
    f = kv(get(f"/fill?{i}", timeout=20))
except Exception as e:
    f = repr(e)
s.close()
t, code = wait_ended(i, limit=2.0)
if t is None:
    FAIL.append(f"(5) the handler's recv did not return within 2 s of the client's close (fill {f})")
s, rest = connect("/echo")
s.settimeout(10)
try:
    s.sendall(masked(1, b"after"))
    e5 = Reader(s, rest).frame() == (1, b"after")
except Exception as e:
    e5 = repr(e)
if e5 is not True:
    FAIL.append(f"(5) echo after the teardown: {e5}")
s.close()
print(f"(5) fill {f}; handler recv returned {t and round(t, 3)} s after the close (code {code}); echo after: {e5}")

# ── (6) no TLS bytes after a cut record ──────────────────────────────────
raw = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
raw.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
raw.settimeout(10)
raw.connect(("127.0.0.1", port))
inc, outg = ssl.MemoryBIO(), ssl.MemoryBIO()
so = CTX.wrap_bio(inc, outg, server_hostname="localhost")
def pump_out():
    d = outg.read()
    if d: raw.sendall(d)
plain = bytearray()
def pump_in(need):
    """Read raw bytes until [need] plaintext bytes are buffered."""
    while len(plain) < need:
        try:
            plain.extend(so.read(1 << 16)); continue
        except ssl.SSLWantReadError:
            pass
        c = raw.recv(1 << 16)
        if not c: raise EOFError("closed")
        inc.write(c)
while True:
    try:
        so.do_handshake(); break
    except ssl.SSLWantReadError:
        pump_out()
        c = raw.recv(1 << 16)
        if not c: raise SystemExit("(6) handshake: closed")
        inc.write(c)
pump_out()
key = base64.b64encode(os.urandom(16)).decode()
so.write((f"GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
          f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
pump_out()
while b"\r\n\r\n" not in plain:
    pump_in(len(plain) + 1)
head, _, rest = bytes(plain).partition(b"\r\n\r\n")
plain[:] = rest
pump_in(2)
n = plain[1] & 0x7F
pump_in(2 + n)
i6 = bytes(plain[2:2 + n]).decode()[3:]
del plain[:2 + n]
try:
    f6 = kv(get(f"/fill?{i6}", timeout=20))
except Exception as e:
    f6 = repr(e)
so.write(masked(8, struct.pack(">H", 1000)))
pump_out()
t6, _ = wait_ended(i6, limit=2.0)
got_raw, err6, eof6 = 0, None, False
raw.settimeout(10)
try:
    while True:
        c = raw.recv(1 << 16)
        if not c:
            eof6 = True; break
        got_raw += len(c)
        inc.write(c)
        while True:
            try:
                plain.extend(so.read(1 << 16))
            except ssl.SSLWantReadError:
                break
            if len(plain) > (1 << 20): del plain[:]
except (ConnectionError, socket.timeout) as e:
    eof6 = isinstance(e, ConnectionError)
except ssl.SSLZeroReturnError:
    eof6 = True                      # a clean close_notify: the queue was not dirty
except ssl.SSLError as e:
    err6 = repr(e)
raw.close()
if t6 is None:
    FAIL.append(f"(6) the handler did not return within 2 s of the client's Close (fill {f6})")
if err6:
    FAIL.append(f"(6) the stream did not decrypt after the teardown: {err6} (bytes after a cut record?)")
if not eof6 and not err6:
    FAIL.append("(6) the stream did not end after the teardown")
print(f"(6) fill {f6}; handler returned {t6 and round(t6, 3)} s after the Close; read {got_raw} raw bytes to the end; decrypt error: {err6}")

try:
    alive = get("/") == "ok"
except Exception:
    alive = False
if not alive:
    FAIL.append("server died")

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

if [ $FAILED -ne 0 ]; then echo "FAIL: test_wss_sendq"; exit 1; fi
echo "PASS: test_wss_sendq"
