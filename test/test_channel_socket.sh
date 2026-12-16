#!/bin/bash
# test/test_channel_socket.sh
#
# ChannelSocket.plug_for (stdlib/channel_socket.march) against
# test/native/channel_socket_frames.march, a compiled server with one route,
# "room:*". No client frame may take the server down, and each gets the
# reply the Phoenix channel protocol expects on this connection:
#
#   (a) heartbeat (topic "phoenix", event "heartbeat"): phx_reply ok, same ref.
#   (b) phx_join on a topic no route matches: phx_reply error "unmatched topic".
#   (c) phx_join on a routed topic: a phx_reply (error until channel processes
#       exist: specs/todos/2026-11-11-channel-socket-join-is-a-stub.md), then
#       an event on that topic: a phx_reply error.
#   (d) phx_join on a routed topic, then the client disconnects.
#   (e) phx_leave on a topic that was never joined: a phx_reply.
#   (f) text that is not a channel message: ignored, and a heartbeat after it
#       on the same connection is still answered.
#
# After every case the server must still answer HTTP. Before the fix (a) to
# (d) each killed a compiled server with SIGSEGV: the replies were cast to
# pid 0.
#
# Each case runs on the event loop and on the thread pool.
#
# Standalone (not a dune test), like test_ws_abort.sh:
#   bash test/test_channel_socket.sh
#   CSF_MODES="evloop" bash test/test_channel_socket.sh
set -e

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
PORT=${CSF_PORT:-9898}
MODES=${CSF_MODES:-"evloop pool"}
TMP="$(mktemp -d "${TMPDIR:-/tmp}/march_channel_socket.XXXXXX")"
BIN="$TMP/channel_socket_frames"
ulimit -c 0 2>/dev/null || true

echo "=== Compiling test/native/channel_socket_frames.march ==="
"$MARCH_BIN" --compile "$HERE/native/channel_socket_frames.march" -o "$BIN" >"$TMP/compile.log" 2>&1 || {
  cat "$TMP/compile.log"; echo "FAIL: compile"; rm -rf "$TMP"; exit 1;
}

cleanup() {
  if [ -n "$SERVER_PID" ]; then kill -9 "$SERVER_PID" 2>/dev/null || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

FAILED=0
for mode in $MODES; do
  case "$mode" in
    evloop) ENVS="MARCH_HTTP_EVLOOP=1" ;;
    pool)   ENVS="MARCH_HTTP_EVLOOP=0" ;;
    *) echo "unknown mode $mode"; exit 2 ;;
  esac

  set +e
  python3 - "$PORT" "$mode" "$BIN" "$TMP" "$ENVS" <<'PY'
import base64, json, os, socket, struct, subprocess, sys, time, urllib.request

port, mode, binary, tmp, envs = int(sys.argv[1]), sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]
FAIL = []
server = None

def start():
    global server
    env = dict(os.environ, CSF_PORT=str(port))
    for kv in envs.split():
        k, v = kv.split("=", 1)
        env[k] = v
    log = open(os.path.join(tmp, f"server-{mode}.log"), "ab")
    server = subprocess.Popen([binary], env=env, stdout=log, stderr=log)
    for _ in range(80):
        if alive():
            return
        time.sleep(0.1)
    raise SystemExit("server did not start")

def alive():
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{port}/", timeout=2) as r:
            return r.read() == b"ok"
    except Exception:
        return False

def connect():
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(5)
    s.connect(("127.0.0.1", port))
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET /socket/websocket HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
               f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        c = s.recv(4096)
        if not c: raise RuntimeError("handshake: closed")
        buf += c
    head, rest = buf.split(b"\r\n\r\n", 1)
    if b" 101 " not in head.split(b"\r\n")[0]:
        raise RuntimeError("handshake failed: " + head.decode(errors="replace"))
    return s, bytearray(rest)

def masked(opcode, payload):
    m = os.urandom(4)
    return bytes([0x80 | opcode, 0x80 | len(payload)]) + m + bytes(b ^ m[i % 4] for i, b in enumerate(payload))

def send(s, join_ref, ref, topic, event):
    msg = json.dumps({"join_ref": join_ref, "ref": ref, "topic": topic, "event": event, "payload": {}},
                     separators=(",", ":"))
    s.sendall(masked(1, msg.encode()))

def exact(s, buf, n):
    while len(buf) < n:
        c = s.recv(1 << 16)
        if not c: raise EOFError("closed")
        buf += c
    out = bytes(buf[:n]); del buf[:n]
    return out

def reply(s, buf):
    b0, b1 = exact(s, buf, 2)
    n = b1 & 0x7F
    if n == 126: n = struct.unpack(">H", exact(s, buf, 2))[0]
    p = exact(s, buf, n)
    if b0 & 0x0F != 1:
        raise RuntimeError(f"opcode {b0 & 0x0F}, payload {p[:40]!r}")
    return json.loads(p)

def want(case, got, ref, topic, status, reason=None):
    ok = (got.get("event") == "phx_reply" and got.get("ref") == ref and got.get("topic") == topic
          and got.get("payload", {}).get("status") == status)
    if ok and reason is not None:
        ok = got["payload"].get("response", {}).get("reason") == reason
    if not ok:
        FAIL.append(f"({case}) got {got}, want phx_reply ref={ref} topic={topic} status={status} reason={reason}")

def case(name, body):
    if server.poll() is not None:
        start()
    try:
        body()
    except Exception as e:
        FAIL.append(f"({name}) {e!r}")
    time.sleep(0.3)
    code = server.poll()
    if code is not None:
        FAIL.append(f"({name}) the server died, exit {code}")
    elif not alive():
        FAIL.append(f"({name}) the server no longer answers HTTP")
    print(f"({name}) done; server alive: {server.poll() is None}")

def a():
    s, buf = connect()
    send(s, None, "7", "phoenix", "heartbeat")
    want("a", reply(s, buf), "7", "phoenix", "ok")
    s.close()

def b():
    s, buf = connect()
    send(s, "1", "1", "game:9", "phx_join")
    want("b", reply(s, buf), "1", "game:9", "error", "unmatched topic")
    s.close()

def c():
    s, buf = connect()
    send(s, "1", "1", "room:lobby", "phx_join")
    got = reply(s, buf)
    if got.get("event") != "phx_reply" or got.get("ref") != "1":
        FAIL.append(f"(c) join got {got}")
    send(s, "1", "2", "room:lobby", "new_msg")
    want("c", reply(s, buf), "2", "room:lobby", "error")
    s.close()

def d():
    s, buf = connect()
    send(s, "1", "1", "room:lobby", "phx_join")
    reply(s, buf)
    s.sendall(masked(8, struct.pack(">H", 1000)))
    s.close()

def e():
    s, buf = connect()
    send(s, "1", "3", "room:lobby", "phx_leave")
    got = reply(s, buf)
    if got.get("event") != "phx_reply" or got.get("ref") != "3":
        FAIL.append(f"(e) leave got {got}")
    s.close()

def f():
    s, buf = connect()
    s.sendall(masked(1, b"not a channel message"))
    send(s, None, "8", "phoenix", "heartbeat")
    want("f", reply(s, buf), "8", "phoenix", "ok")
    s.close()

start()
try:
    for name, body in (("a", a), ("b", b), ("c", c), ("d", d), ("e", e), ("f", f)):
        case(name, body)
finally:
    if server.poll() is None:
        server.kill()

if FAIL:
    for x in FAIL: print(f"FAIL [{mode}]:", x)
    sys.exit(1)
PY
  rc=$?
  set -e
  if [ $rc -ne 0 ]; then
    echo "--- server log ($mode) ---"; tail -20 "$TMP/server-$mode.log" 2>/dev/null
    FAILED=1
  fi
  sleep 0.2
done

if [ $FAILED -ne 0 ]; then echo "FAIL: test_channel_socket"; exit 1; fi
echo "PASS: test_channel_socket"
