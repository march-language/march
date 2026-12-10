#!/bin/bash
# test/test_ws_keepalive.sh
#
# TCP keepalive on upgraded WebSockets (runtime/march_http.c,
# ws_keepalive_apply) against test/native/ws_keepalive.march. A peer that
# vanishes without a FIN or RST must be noticed by the kernel, and the
# handler's parked recv must then return Close(1001).
#
#   (a) MARCH_WS_KEEPALIVE_IDLE=2 _INTERVAL=1 _COUNT=2: `ss` shows a keepalive
#       timer on the server's side of the WebSocket. Then iptables drops every
#       packet between the server and that one client port, so the client
#       vanishes silently: /ended reports ended with code 1001 within 15 s,
#       and /ok still answers.
#   (e) On the same server, an HTTP keep-alive connection held open after a
#       request shows no keepalive timer (plain HTTP is out of scope).
#   (b) MARCH_WS_KEEPALIVE_IDLE=0: no keepalive timer on the WebSocket.
#   (c) MARCH_WS_KEEPALIVE_IDLE=abc _INTERVAL=-5, and on a second server the
#       over-range IDLE=99999 _INTERVAL=40000 _COUNT=128 (limits 32767, 32767,
#       127): the defaults apply, so the keepalive timer shows 50-60 s
#       remaining (default idle 60 s), not the kernel's 7200 s.
#   (d) MARCH_WS_OS_THREADS=1 with (a)'s settings: (a) again, on the
#       OS-thread upgrade path.
#
# Needs Linux (`ss`) and passwordless `sudo iptables`; anywhere else (macOS,
# a dev box without root) it prints SKIP and exits 0. CI runs it on Ubuntu
# with WSK_REQUIRE=1, which turns that SKIP into a failure, so a runner that
# lost sudo or iptables cannot pass it silently.
#
# Standalone (not a dune test), like test_ws_abort.sh:
#   bash test/test_ws_keepalive.sh
#   WSK_BIN=/path/to/prebuilt/server bash test/test_ws_keepalive.sh
set -e

if [ "$(uname -s)" != Linux ] || ! command -v ss >/dev/null 2>&1 \
   || ! sudo -n iptables -w -L -n >/dev/null 2>&1; then
  if [ -n "$WSK_REQUIRE" ]; then
    echo "FAIL: test_ws_keepalive needs Linux + sudo iptables (WSK_REQUIRE is set)"
    exit 1
  fi
  echo "SKIP: needs Linux + sudo iptables"
  exit 0
fi

HERE="$(cd "$(dirname "$0")" && pwd)"
MARCH_BIN="$HERE/../_build/default/bin/main.exe"
if [ ! -f "$MARCH_BIN" ]; then
  MARCH_BIN="$(which march 2>/dev/null || echo march)"
fi
PORT=${WSK_PORT:-9896}
TMP="$(mktemp -d "${TMPDIR:-/tmp}/march_ws_keepalive.XXXXXX")"
BIN="$TMP/ws_keepalive"
RULES="$TMP/rules"          # one iptables rule spec per line, for cleanup
: >"$RULES"
ulimit -c 0 2>/dev/null || true

if [ -n "$WSK_BIN" ]; then
  BIN="$WSK_BIN"
else
  echo "=== Compiling test/native/ws_keepalive.march ==="
  "$MARCH_BIN" --compile "$HERE/native/ws_keepalive.march" -o "$BIN"
fi

SERVER_PID=""

stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill -9 "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
}

# Delete every rule the client inserted (each as often as it is present), so
# a failed or interrupted run never leaves the runner dropping packets.
drop_rules() {
  while read -r chain spec; do
    [ -n "$chain" ] || continue
    # shellcheck disable=SC2086
    while sudo -n iptables -w -C "$chain" $spec 2>/dev/null; do
      sudo -n iptables -w -D "$chain" $spec 2>/dev/null || break
    done
  done <"$RULES"
}

cleanup() {
  drop_rules
  stop_server
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# start_server LABEL [VAR=value ...]: the fixture on $PORT with the given
# environment (and no inherited MARCH_WS_* settings).
start_server() {
  local label="$1"; shift
  echo "=== ($label) server on :$PORT: $* ==="
  env -u MARCH_WS_KEEPALIVE_IDLE -u MARCH_WS_KEEPALIVE_INTERVAL \
      -u MARCH_WS_KEEPALIVE_COUNT -u MARCH_WS_OS_THREADS \
      WSK_PORT="$PORT" "$@" "$BIN" >"$TMP/server-$label.log" 2>&1 &
  SERVER_PID=$!
  for _ in $(seq 1 40); do
    if curl -s -m 2 -o /dev/null "http://127.0.0.1:$PORT/ok"; then return 0; fi
    sleep 0.25
  done
  echo "FAIL: ($label) server did not start"; tail -20 "$TMP/server-$label.log"
  exit 1
}

# run_case CASE...: the Python client below, for the server now running.
run_case() {
  set +e
  python3 - "$PORT" "$RULES" "$@" <<'PY'
import base64, os, re, socket, struct, subprocess, sys, time, urllib.request

port, rules_file, cases = int(sys.argv[1]), sys.argv[2], sys.argv[3:]
FAIL = []

def connect_ws():
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET /ws HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n"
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
    # The first frame: "id:<i>" (server frames are unmasked, short here).
    while len(rest) < 2:
        rest += s.recv(4096)
    n = rest[1] & 0x7F
    while len(rest) < 2 + n:
        rest += s.recv(4096)
    p = rest[2:2 + n]
    assert rest[0] & 0x0F == 1 and p.startswith(b"id:"), rest[:40]
    return s, p[3:].decode()

def get(path):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}{path}", timeout=10) as r:
        return r.read().decode()

def kv(s):
    return dict(p.split("=", 1) for p in s.split())

def ss_line(cport):
    """The server side of the connection from client port cport, as `ss`
    prints it (state ESTABLISHED, local port = the server's), or None."""
    out = subprocess.run(
        ["ss", "-tnoH", "state", "established",
         f"( sport = :{port} and dport = :{cport} )"],
        capture_output=True, text=True).stdout.strip()
    return out or None

def parse_ss_time(t):
    # iproute2 print_ms_timer: "1min", "1min5sec", "59sec", "1.900ms", "500ms".
    m = re.fullmatch(r"(?:(\d+)min)?(?:(\d+)(?:sec|\.))?(?:(\d+)ms)?", t)
    if not m or not any(m.groups()):
        return None
    mins, secs, ms = (int(g) if g else 0 for g in m.groups())
    return mins * 60 + secs + ms / 1000.0

def keepalive_remaining(line):
    """Seconds left on the keepalive timer in an `ss -o` line, or None."""
    m = re.search(r"timer:\(keepalive,([^,]+),", line or "")
    return parse_ss_time(m.group(1)) if m else None

def ipt(op, chain, spec):
    return subprocess.run(["sudo", "-n", "iptables", "-w", op, chain] + spec.split(),
                          capture_output=True, text=True)

def vanish(cport):
    """Drop everything between the server and client port cport, both ways:
    client->server at INPUT, server->client at OUTPUT."""
    specs = [("INPUT", f"-p tcp --sport {cport} -j DROP"),
             ("OUTPUT", f"-p tcp --dport {cport} -j DROP")]
    with open(rules_file, "a") as f:     # recorded first: the shell's trap deletes them
        for chain, spec in specs:
            f.write(f"{chain} {spec}\n")
    for chain, spec in specs:
        r = ipt("-I", chain, spec)
        if r.returncode != 0:
            raise SystemExit(f"iptables -I {chain} {spec}: {r.stderr.strip()}")
    return specs

def unvanish(specs):
    for chain, spec in specs:
        while ipt("-C", chain, spec).returncode == 0:
            if ipt("-D", chain, spec).returncode != 0:
                break

def wait_ended(i, limit):
    t0 = time.time()
    while time.time() - t0 < limit:
        d = kv(get(f"/ended?{i}"))
        if d["ended"] == "1":
            return time.time() - t0, d["code"]
        time.sleep(0.2)
    return None, None

def case_dead_peer(tag):
    s, i = connect_ws()
    cport = s.getsockname()[1]
    time.sleep(0.2)                      # the client's ACK of the id frame lands
    line = ss_line(cport)
    left = keepalive_remaining(line)
    if left is None or left > 2.0:
        FAIL.append(f"({tag}) want a keepalive timer of at most 2 s on the WebSocket, ss: {line!r}")
    specs = vanish(cport)
    try:
        t, code = wait_ended(i, 15.0)
    finally:
        unvanish(specs)
    if t is None:
        FAIL.append(f"({tag}) the handler's recv did not return within 15 s of the peer vanishing")
    elif code != "1001":
        FAIL.append(f"({tag}) the handler's recv returned Close({code}), want Close(1001)")
    try:
        alive = get("/ok") == "ok"
    except Exception as e:
        alive = repr(e)
    if alive is not True:
        FAIL.append(f"({tag}) /ok after the dead peer: {alive}")
    s.close()
    print(f"({tag}) ss: {line}; recv returned {t and round(t, 1)} s after the drop with code {code}; /ok: {alive}")

def case_http_no_keepalive(tag):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.sendall(f"GET /ok HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n".encode())
    buf = b""
    while not (b"\r\n\r\n" in buf and buf.endswith(b"ok")):
        c = s.recv(4096)
        if not c: break
        buf += c
    cport = s.getsockname()[1]
    time.sleep(0.2)
    line = ss_line(cport)
    if line is None:
        FAIL.append(f"({tag}) the HTTP keep-alive connection is not ESTABLISHED on the server: {buf[:60]!r}")
    elif "keepalive" in line:
        FAIL.append(f"({tag}) a plain HTTP connection got a keepalive timer: {line!r}")
    s.close()
    print(f"({tag}) HTTP keep-alive connection, ss: {line}")

def case_no_keepalive(tag):
    s, i = connect_ws()
    cport = s.getsockname()[1]
    time.sleep(0.2)
    line = ss_line(cport)
    if line is None:
        FAIL.append(f"({tag}) the WebSocket is not ESTABLISHED on the server")
    elif "keepalive" in line:
        FAIL.append(f"({tag}) MARCH_WS_KEEPALIVE_IDLE=0 still set a keepalive timer: {line!r}")
    s.close()
    print(f"({tag}) ss: {line}")

def case_defaults(tag):
    s, i = connect_ws()
    cport = s.getsockname()[1]
    time.sleep(0.2)
    line = ss_line(cport)
    left = keepalive_remaining(line)
    if left is None or not (50.0 <= left <= 60.0):
        FAIL.append(f"({tag}) want a keepalive timer with 50-60 s left (the default idle), ss: {line!r}")
    try:
        alive = get("/ok") == "ok"
    except Exception as e:
        alive = repr(e)
    if alive is not True:
        FAIL.append(f"({tag}) /ok: {alive}")
    s.close()
    print(f"({tag}) ss: {line}; keepalive left {left} s; /ok: {alive}")

CASES = {"a": case_dead_peer, "d": case_dead_peer, "e": case_http_no_keepalive,
         "b": case_no_keepalive, "c": case_defaults}
for c in cases:
    CASES[c](c)

if FAIL:
    for f in FAIL: print("FAIL:", f)
    sys.exit(1)
PY
  local rc=$?
  set -e
  return $rc
}

FAILED=0
check() {  # check LABEL CASES...: run, and on failure show the server log
  local label="$1"; shift
  if ! run_case "$@"; then
    echo "--- server log ($label) ---"; tail -20 "$TMP/server-$label.log"
    FAILED=1
  fi
  drop_rules
  stop_server
}

start_server a MARCH_WS_KEEPALIVE_IDLE=2 MARCH_WS_KEEPALIVE_INTERVAL=1 MARCH_WS_KEEPALIVE_COUNT=2
check a a e

start_server b MARCH_WS_KEEPALIVE_IDLE=0
check b b

start_server c MARCH_WS_KEEPALIVE_IDLE=abc MARCH_WS_KEEPALIVE_INTERVAL=-5
check c c

start_server c-range MARCH_WS_KEEPALIVE_IDLE=99999 MARCH_WS_KEEPALIVE_INTERVAL=40000 MARCH_WS_KEEPALIVE_COUNT=128
check c-range c

start_server d MARCH_WS_OS_THREADS=1 MARCH_WS_KEEPALIVE_IDLE=2 MARCH_WS_KEEPALIVE_INTERVAL=1 MARCH_WS_KEEPALIVE_COUNT=2
check d d

if [ "$FAILED" -ne 0 ]; then
  echo "FAIL: test_ws_keepalive"; exit 1
fi
echo "PASS: test_ws_keepalive"
