"""test/http_arena_client.py: HTTP Arena's checks for /json, /ws and /delay.

Run by test/test_http_arena.sh against a compiled examples/http_arena.march.
Python standard library only. Each check follows the profile's validation
rules (https://http-arena.com/docs/test-profiles/): `json` (h1), `echo-ws`
(ws) and `async` (h1). Usage: http_arena_client.py PORT [DELAY_FANOUT]
"""
import asyncio
import base64
import hashlib
import http.client
import json
import os
import random
import socket
import struct
import sys
import threading
import time

PORT = int(sys.argv[1])
FANOUT = int(sys.argv[2]) if len(sys.argv) > 2 else 2000
FAILS = []


def check(cond, what):
    print(("ok   " if cond else "FAIL ") + what, flush=True)
    if not cond:
        FAILS.append(what)


# ── json ────────────────────────────────────────────────────────────────

def transform(v, k):
    """Arena's reference (scripts/json_bodies.py): reverse, then rotate right by k."""
    if isinstance(v, list):
        items = [transform(x, k) for x in reversed(v)]
        n = len(items)
        r = k % n if n else 0
        return items[n - r:] + items[:n - r] if r else items
    if isinstance(v, dict):
        return {a: transform(b, k) for a, b in v.items()}
    return v


def no_dup(pairs):
    out = {}
    for a, b in pairs:
        if a in out:
            raise ValueError("duplicate key " + a)
        out[a] = b
    return out


def strict(text):
    def refuse(c):
        raise ValueError(c)
    return json.loads(text, object_pairs_hook=no_dup, parse_constant=refuse)


def same(a, b):
    """Equal with types kept: 1 is not 1.0, True is not 1."""
    if type(a) is not type(b):
        return False
    if isinstance(a, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    if isinstance(a, dict):
        return a.keys() == b.keys() and all(same(a[x], b[x]) for x in a)
    return a == b


def post_json(conn, k, body):
    conn.request("POST", "/json?k=%d" % k, body=body,
                 headers={"Content-Type": "application/json"})
    r = conn.getresponse()
    return r.status, r.getheader("Content-Type") or "", r.read()


def json_round_trip(conn, doc, k, what):
    status, ctype, body = post_json(conn, k, json.dumps(doc).encode())
    if status != 200:
        check(False, "%s: status %d" % (what, status))
        return
    check("application/json" in ctype, what + ": Content-Type is application/json")
    try:
        got = strict(body)
    except ValueError as e:
        check(False, "%s: response is not strict JSON (%s)" % (what, e))
        return
    check(same(got, transform(doc, k)), what + ": arrays reversed and rotated, values kept")


def nested(depth):
    v = [1, 2.5]
    for i in range(depth - 1):
        v = {"d%d" % i: [v, i]} if i % 2 else [v, "x", None]
    return v


def json_checks():
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=30)
    # The docs' example, k = 2.
    status, _, body = post_json(conn, 2, b'{"tags":["a","b","c","d"],"lines":[1,2,3]}')
    check(status == 200 and strict(body) == {"tags": ["b", "a", "d", "c"], "lines": [2, 1, 3]},
          "json: the docs' k=2 example")
    rng = random.Random(1605)
    doc = {"id": 9007199254740991, "neg": -9007199254740991, "f": 0.1, "e": 1.5e-7,
           "big": 1.7976931348623157e308, "t": True, "n": None, "s": "éA😀\n\"",
           "empty_a": [], "empty_o": {}, "Name": 1, "name": 2,
           "rows": [{"k": i, "v": [rng.random() for _ in range(i % 7)]} for i in range(40)]}
    # Three documents on one connection (keep-alive), each with its own 9-digit k.
    for i in range(3):
        json_round_trip(conn, doc, rng.randrange(10**8, 10**9), "json: keep-alive document %d" % (i + 1))
    json_round_trip(conn, nested(32), 7, "json: 32 levels of nesting")
    # A 1 MiB body, exactly.
    filler = [rng.randrange(-10**6, 10**6) for _ in range(120000)]
    big = {"a": filler, "pad": ""}
    raw = json.dumps(big, separators=(",", ":"))
    big["pad"] = "p" * (1048576 - len(raw.encode()))
    body = json.dumps(big, separators=(",", ":")).encode()
    check(len(body) == 1048576, "json: the large body is 1 MiB")
    status, _, out = post_json(conn, 123456789, body)
    check(status == 200 and same(strict(out), transform(big, 123456789)), "json: a 1 MiB body round-trips")
    for bad in [body[: len(body) // 2], b'{"a":[1,2}', b'[1,]', b'{"a" 1}', b'[01]', b'"\x01"', b'[1] x']:
        status, _, _ = post_json(conn, 1, bad)
        check(400 <= status < 500, "json: malformed body %r... gets a 4xx (%d)" % (bad[:16], status))
    conn.close()
    # 32 documents at once on 32 connections, each with its own k.
    results = [None] * 32

    def one(i):
        c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=30)
        k = 1000 + i
        d = {"i": i, "xs": list(range(i + 2)), "ys": [[i, "a"], [True, None, 1.25]]}
        status, _, b = post_json(c, k, json.dumps(d).encode())
        results[i] = status == 200 and same(strict(b), transform(d, k))
        c.close()
    threads = [threading.Thread(target=one, args=(i,)) for i in range(32)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    check(all(results), "json: 32 concurrent documents, each with its own k")


# ── echo-ws ─────────────────────────────────────────────────────────────

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise EOFError("connection closed")
        buf += chunk
    return buf


def send_frame(s, opcode, payload):
    mask = os.urandom(4)
    n = len(payload)
    if n < 126:
        head = struct.pack("!BB", 0x80 | opcode, 0x80 | n)
    elif n < 65536:
        head = struct.pack("!BBH", 0x80 | opcode, 0x80 | 126, n)
    else:
        head = struct.pack("!BBQ", 0x80 | opcode, 0x80 | 127, n)
    s.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))


def recv_frame(s):
    b0, b1 = recv_exact(s, 2)
    n = b1 & 0x7F
    if n == 126:
        n = struct.unpack("!H", recv_exact(s, 2))[0]
    elif n == 127:
        n = struct.unpack("!Q", recv_exact(s, 8))[0]
    return b0 & 0x0F, recv_exact(s, n)


def ws_open():
    s = socket.create_connection(("127.0.0.1", PORT), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET /ws HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n"
               "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
               "Sec-WebSocket-Version: 13\r\n\r\n" % key).encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = s.recv(1)
        if not chunk:
            raise EOFError("closed during the handshake")
        head += chunk
    want = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
    lines = head.decode().split("\r\n")
    ok = lines[0].startswith("HTTP/1.1 101") and any(
        l.lower().startswith("sec-websocket-accept:") and l.split(":", 1)[1].strip() == want for l in lines)
    return s, ok


def ws_checks():
    # A plain GET to the socket's route, without the handshake headers.
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    c.request("GET", "/ws")
    try:
        status = c.getresponse().status
    except (http.client.HTTPException, OSError) as e:
        status = "no answer: " + type(e).__name__
    c.close()
    check(isinstance(status, int) and 400 <= status < 500,
          "echo-ws: a GET /ws without a handshake gets a 4xx (%s)" % status)
    s, ok = ws_open()
    check(ok, "echo-ws: 101 with the right Sec-WebSocket-Accept")
    text = "HttpArena-validate-" + os.urandom(8).hex()
    send_frame(s, 1, text.encode())
    check(recv_frame(s) == (1, text.encode()), "echo-ws: a text message comes back as text")
    blob = os.urandom(256)
    send_frame(s, 2, blob)
    check(recv_frame(s) == (2, blob), "echo-ws: 256 random bytes come back as binary")
    msgs = [("m%d-" % i + os.urandom(4).hex()).encode() for i in range(5)]
    for m in msgs:
        send_frame(s, 1, m)
    check([recv_frame(s) for _ in msgs] == [(1, m) for m in msgs], "echo-ws: 5 messages back to back, in order")
    send_frame(s, 9, b"hb")
    check(recv_frame(s)[0] == 10, "echo-ws: a Ping gets a Pong")
    send_frame(s, 8, struct.pack("!H", 1000) + b"validate done")
    op, payload = recv_frame(s)
    check(op == 8 and payload[:2] == struct.pack("!H", 1000), "echo-ws: Close is answered with Close(1000)")
    s.close()


# ── async ───────────────────────────────────────────────────────────────

def get(path):
    c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=30)
    t0 = time.monotonic()
    c.request("GET", path)
    r = c.getresponse()
    body = r.read().decode()
    took = (time.monotonic() - t0) * 1000
    ctype = r.getheader("Content-Type") or ""
    c.close()
    return r.status, ctype, body, took


async def fanout(n, ms):
    """n connections each GET /delay/ms at once; how long until all answered."""
    async def one():
        r, w = await asyncio.open_connection("127.0.0.1", PORT)
        w.write(("GET /delay/%d HTTP/1.1\r\nHost: localhost\r\n\r\n" % ms).encode())
        await w.drain()
        data = b""
        while not data.endswith(("\r\n\r\n%d" % ms).encode()):
            chunk = await r.read(4096)
            if not chunk:
                break
            data += chunk
        w.close()
        return data.startswith(b"HTTP/1.1 200")
    t0 = time.monotonic()
    oks = await asyncio.gather(*[one() for _ in range(n)], return_exceptions=True)
    return sum(1 for o in oks if o is True), (time.monotonic() - t0) * 1000


def async_checks():
    status, ctype, body, _ = get("/delay/0")
    check(status == 200 and body == "0" and "text/plain" in ctype, "async: /delay/0 answers 0 as text/plain")
    rng = random.Random(7)
    # Twenty random delays: a wait that ends early (a clock read in whole
    # milliseconds) shows up within a few.
    early = []
    for _ in range(20):
        ms = rng.randrange(10, 91)
        status, _, body, took = get("/delay/%d" % ms)
        if not (status == 200 and body == str(ms) and took >= ms):
            early.append("/delay/%d: %d %r after %.2f ms" % (ms, status, body, took))
    check(not early, "async: 20 random /delay/10..90 each answer their value, none early %s" % early)
    _, _, _, slow = get("/delay/500")
    _, _, _, fast = get("/delay/10")
    check(slow - fast >= 300, "async: /delay/500 takes 300 ms more than /delay/10 (%.0f vs %.0f)" % (slow, fast))
    check(fast < 2000, "async: /delay/10 within 2 s")
    # 32 at once, delays 100..499: each takes its own delay, and they overlap.
    delays = [rng.randrange(100, 500) for _ in range(32)]
    out = [None] * 32

    def one(i):
        out[i] = get("/delay/%d" % delays[i])
    t0 = time.monotonic()
    threads = [threading.Thread(target=one, args=(i,)) for i in range(32)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    wall = (time.monotonic() - t0) * 1000
    check(all(o[0] == 200 and o[2] == str(d) and o[3] >= d for o, d in zip(out, delays)),
          "async: 32 overlapping delays each answered with its own value, no early ones")
    check(wall < max(delays) + 1500, "async: the 32 overlap (%.0f ms for a longest of %d)" % (wall, max(delays)))
    for v in ["-5", "abc", "999999999"]:
        status, _, _, _ = get("/delay/" + v)
        check(status == 400, "async: /delay/%s gets a 400" % v)
    # Many parked at once: a handler that sleeps parks its green thread, so
    # FANOUT waits of 300 ms finish in about 300 ms, not FANOUT/threads x 300.
    ok, wall = asyncio.run(fanout(FANOUT, 300))
    check(ok == FANOUT, "async: %d concurrent /delay/300 all answered (%d)" % (FANOUT, ok))
    check(wall < 5000, "async: %d concurrent /delay/300 took %.0f ms (parked, not one thread each)" % (FANOUT, wall))


if __name__ == "__main__":
    json_checks()
    ws_checks()
    async_checks()
    print("%d failed" % len(FAILS))
    sys.exit(1 if FAILS else 0)
