#!/bin/bash
# test/test_channel_socket.sh
#
# ChannelSocket.plug_for (stdlib/channel_socket.march) against
# test/native/channel_socket_frames.march, a compiled server with one route,
# "room:*", whose channel counts events (see the fixture's header). No client
# frame may take the server down, and each gets what the channel
# protocol expects on this connection:
#
#   (a) heartbeat (topic "march", event "heartbeat"): reply ok, same ref.
#   (b) join on a topic no route matches: reply error "unmatched topic".
#   (c) join on a routed topic: reply ok; then events are answered by
#       the handler with its state carried from one to the next, and an event
#       it does not reply to gets nothing.
#   (d) join, an event, then the client disconnects: the leave callback
#       runs with "disconnect" and the state reached.
#   (e) leave on a topic that was never joined: reply error.
#   (f) text that is not a channel message: ignored, and a heartbeat after it
#       on the same connection is still answered.
#   (g) a join the handler refuses: reply error with its reason, and the
#       topic is not joined afterwards.
#   (h) leave on a joined topic: reply ok, then close; the leave
#       callback runs with "leave"; the topic is not joined afterwards.
#   (i) a second join on a joined topic: the first channel gets close
#       under its own join_ref and its leave callback ("rejoin"); the new
#       channel starts from fresh state.
#   (j) a handler that returns Stop: close, leave callback, not joined.
#   (k) two topics on one connection keep separate state.
#   (l) a push a handler sends to its own channel arrives after its reply,
#       and a message for handle_info is pushed on by it.
#   (m) the same push through Channel.push(sock, ...), which cast to the
#       socket's transport pid 0 before 2026-12-20 (a crash compiled).
#   (n) a handler that panics ends its channel only: the client gets
#       `error` on the topic, the topic is no longer joined, the panic is
#       logged, and the connection and server keep serving. A join callback
#       that panics answers the join with error "crashed". Before
#       2026-12-20 the panic ended the whole server.
#
# After every case the server must still answer HTTP. Before the 2026-12-16
# fix (a) to (d) each killed a compiled server with SIGSEGV: the replies were
# cast to pid 0.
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

def want(case, got, ref, topic, status, reason=None, response=None):
    ok = (got.get("event") == "reply" and got.get("ref") == ref and got.get("topic") == topic
          and got.get("payload", {}).get("status") == status)
    if ok and reason is not None:
        ok = got["payload"].get("response", {}).get("reason") == reason
    if ok and response is not None:
        ok = got["payload"].get("response") == response
    if not ok:
        FAIL.append(f"({case}) got {got}, want reply ref={ref} topic={topic} status={status} "
                    f"reason={reason} response={response}")

def want_event(case, got, join_ref, topic, event, payload=None):
    ok = got.get("event") == event and got.get("topic") == topic and got.get("join_ref") == join_ref
    if ok and payload is not None:
        ok = got.get("payload") == payload
    if not ok:
        FAIL.append(f"({case}) got {got}, want {event} topic={topic} join_ref={join_ref} payload={payload}")

def join(case, s, buf, ref, topic):
    send(s, ref, ref, topic, "join")
    want(case, reply(s, buf), ref, topic, "ok", response={})

def not_joined(case, s, buf, join_ref, ref, topic):
    send(s, join_ref, ref, topic, "count")
    want(case, reply(s, buf), ref, topic, "error", "unmatched topic")

def want_log(case, line):
    # The leave callback prints from the channel process, after the socket
    # loop has moved on: wait for it.
    path = os.path.join(tmp, f"server-{mode}.log")
    for _ in range(50):
        with open(path, "rb") as f:
            if line.encode() in f.read().splitlines():
                return
        time.sleep(0.1)
    FAIL.append(f"({case}) the server never printed {line!r}")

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
    send(s, None, "7", "march", "heartbeat")
    want("a", reply(s, buf), "7", "march", "ok")
    s.close()

def b():
    s, buf = connect()
    send(s, "1", "1", "game:9", "join")
    want("b", reply(s, buf), "1", "game:9", "error", "unmatched topic")
    s.close()

def c():
    s, buf = connect()
    join("c", s, buf, "1", "room:c")
    send(s, "1", "2", "room:c", "count")
    want("c", reply(s, buf), "2", "room:c", "ok", response={"count": 1})
    send(s, "1", "3", "room:c", "quiet")
    send(s, "1", "4", "room:c", "count")
    want("c", reply(s, buf), "4", "room:c", "ok", response={"count": 3})
    send(s, "1", "5", "room:c", "no_such_event")
    want("c", reply(s, buf), "5", "room:c", "error", "unknown event")
    s.close()

def d():
    s, buf = connect()
    join("d", s, buf, "1", "room:d")
    send(s, "1", "2", "room:d", "count")
    want("d", reply(s, buf), "2", "room:d", "ok", response={"count": 1})
    s.sendall(masked(8, struct.pack(">H", 1000)))
    s.close()
    want_log("d", "leave disconnect room:d 1")

def e():
    s, buf = connect()
    send(s, "1", "3", "room:lobby", "leave")
    want("e", reply(s, buf), "3", "room:lobby", "error", "unmatched topic")
    s.close()

def f():
    s, buf = connect()
    s.sendall(masked(1, b"not a channel message"))
    send(s, None, "8", "march", "heartbeat")
    want("f", reply(s, buf), "8", "march", "ok")
    s.close()

def g():
    s, buf = connect()
    send(s, "1", "1", "room:locked", "join")
    want("g", reply(s, buf), "1", "room:locked", "error", "locked")
    not_joined("g", s, buf, "1", "2", "room:locked")
    s.close()

def h():
    s, buf = connect()
    join("h", s, buf, "1", "room:h")
    send(s, "1", "2", "room:h", "leave")
    want("h", reply(s, buf), "2", "room:h", "ok")
    want_event("h", reply(s, buf), "1", "room:h", "close")
    not_joined("h", s, buf, "1", "3", "room:h")
    want_log("h", "leave leave room:h 0")
    s.close()

def i():
    s, buf = connect()
    join("i", s, buf, "1", "room:i")
    send(s, "1", "2", "room:i", "count")
    want("i", reply(s, buf), "2", "room:i", "ok", response={"count": 1})
    send(s, "3", "3", "room:i", "join")
    # The old channel's close and the new one's join reply come from two
    # processes: either order.
    got = [reply(s, buf), reply(s, buf)]
    closes = [m for m in got if m.get("event") == "close"]
    oks = [m for m in got if m.get("event") == "reply"]
    if len(closes) != 1 or len(oks) != 1:
        FAIL.append(f"(i) rejoin got {got}")
    else:
        want_event("i", closes[0], "1", "room:i", "close")
        want("i", oks[0], "3", "room:i", "ok", response={})
    send(s, "3", "4", "room:i", "count")
    want("i", reply(s, buf), "4", "room:i", "ok", response={"count": 1})
    want_log("i", "leave rejoin room:i 1")
    s.close()

def j():
    s, buf = connect()
    join("j", s, buf, "1", "room:j")
    send(s, "1", "2", "room:j", "quit")
    want_event("j", reply(s, buf), "1", "room:j", "close")
    not_joined("j", s, buf, "1", "3", "room:j")
    want_log("j", "leave quit room:j 0")
    s.close()

def k():
    s, buf = connect()
    join("k", s, buf, "1", "room:k1")
    join("k", s, buf, "2", "room:k2")
    send(s, "1", "3", "room:k1", "count")
    want("k", reply(s, buf), "3", "room:k1", "ok", response={"count": 1})
    send(s, "1", "4", "room:k1", "count")
    want("k", reply(s, buf), "4", "room:k1", "ok", response={"count": 2})
    send(s, "2", "5", "room:k2", "count")
    want("k", reply(s, buf), "5", "room:k2", "ok", response={"count": 1})
    s.close()

def l():
    s, buf = connect()
    join("l", s, buf, "1", "room:l")
    send(s, "1", "2", "room:l", "push_me")
    want("l", reply(s, buf), "2", "room:l", "ok")
    want_event("l", reply(s, buf), "1", "room:l", "pushed", {"n": 0})
    send(s, "1", "3", "room:l", "info_me")
    want_event("l", reply(s, buf), "1", "room:l", "tick", {})
    s.close()

def m():
    s, buf = connect()
    join("m", s, buf, "1", "room:m")
    send(s, "1", "2", "room:m", "channel_push")
    want("m", reply(s, buf), "2", "room:m", "ok")
    want_event("m", reply(s, buf), "1", "room:m", "pushed", {"via": "channel"})
    s.close()

def n():
    s, buf = connect()
    join("n", s, buf, "1", "room:n")
    send(s, "1", "2", "room:n", "count")
    want("n", reply(s, buf), "2", "room:n", "ok", response={"count": 1})
    send(s, "1", "3", "room:n", "boom")
    want_event("n", reply(s, buf), "1", "room:n", "error", {"reason": "crashed"})
    not_joined("n", s, buf, "1", "4", "room:n")
    want_log("n", "[ERROR] channel room:n crashed: panic: handler panic")
    # The connection and its other channels keep working.
    join("n", s, buf, "5", "room:n2")
    send(s, "5", "6", "room:n2", "count")
    want("n", reply(s, buf), "6", "room:n2", "ok", response={"count": 1})
    s.close()
    s, buf = connect()
    send(s, "1", "1", "room:boom", "join")
    want("n", reply(s, buf), "1", "room:boom", "error", "crashed")
    not_joined("n", s, buf, "1", "2", "room:boom")
    s.close()

start()
try:
    for name, body in (("a", a), ("b", b), ("c", c), ("d", d), ("e", e), ("f", f),
                       ("g", g), ("h", h), ("i", i), ("j", j), ("k", k), ("l", l), ("m", m), ("n", n)):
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
