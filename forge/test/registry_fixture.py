"""A scripted registry for test_registry_fetch.ml, over TLS.

Usage: registry_fixture.py CERT KEY LOG MODE; prints its port, then serves.
MODE: h2   speaks HTTP/2 to a client that offers it, else HTTP/1.1
      h1   HTTP/1.1 only
      cut  like h2, but stops answering part-way (see below)
      old  like h2, but a registry from before the checksum-named URLs
Appends "PROTOCOL METHOD PATH" to LOG for each request. HTTP/2 is written out by
hand, so that it can use encodings and faults a normal server would not.
"""
import hashlib, json, socket, ssl, struct, sys, threading

cert, key, log_path, mode = sys.argv[1:5]
TARBALL = b"tarball " * 40000          # over 64 KiB: needs our window update
SUM = hashlib.sha256(TARBALL).hexdigest()
lock = threading.Lock()


def log(line):
    with lock, open(log_path, "a") as f:
        f.write(line + "\n")


def answer(method, path):
    """(status, body) of an ordinary request."""
    p = path.split("/")
    if path.startswith("/api/v1/packages/pkg"):
        release = "/api/v1/packages/" + p[4] + "/releases/1.0.0/"
        if len(p) == 5:
            return 200, json.dumps({"name": p[4], "versions": [
                {"version": "1.0.0", "checksum": SUM, "retired": False}]}).encode()
        if path == release + "download":
            return 200, TARBALL
        if mode != "old" and path == release + SUM + ".tar.gz":
            return 200, TARBALL
        if mode != "old" and path == release + "downloads" and method == "POST":
            return 204, b""
        return 404, b"{}"
    return 200, ("body of " + path).encode()


def frame(kind, flags, stream, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([kind, flags]) + struct.pack(">I", stream) + payload


INDEXED = {200: 0x88, 204: 0x89, 404: 0x8D}


def h2_reply(method, path, sid):
    status, body = answer(method, path)
    if path == "/huffman302":           # RFC 7541 C.6.1's own bytes for 302
        return frame(1, 5, sid, b"\x48\x82\x64\x02")
    if path == "/huffman429":           # after a table size update
        return frame(1, 5, sid, b"\x20\x08\x83\x68\x4f\xff")
    if path == "/plain503":
        return frame(1, 5, sid, b"\x08\x03503")
    if path == "/early-and-trailers":   # 103, then 200, body, trailers
        return (frame(1, 4, sid, b"\x08\x03103") + frame(1, 4, sid, b"\x88")
                + frame(0, 0, sid, body) + frame(1, 5, sid, b"\x00\x01a\x01b"))
    if path == "/padded":               # padding and priority on both frames
        return (frame(1, 4 | 8 | 32, sid, b"\x02" + b"\0" * 5 + b"\x88" + b"\0\0")
                + frame(0, 1 | 8, sid, b"\x03" + body + b"\0" * 3))
    if path == "/continued":            # the header block in two frames
        return (frame(1, 0, sid, b"\x88\x00\x01a") + frame(9, 4, sid, b"\x01b")
                + frame(0, 1, sid, body))
    if path == "/reset":
        return frame(3, 0, sid, struct.pack(">I", 2))
    out = frame(1, 4 if body else 5, sid, bytes([INDEXED[status]]))
    chunks = [body[i:i + 16384] for i in range(0, len(body), 16384)]
    for i, c in enumerate(chunks):
        out += frame(0, int(i == len(chunks) - 1), sid, c)
    return out


def read_exact(c, n):
    b = b""
    while len(b) < n:
        more = c.recv(n - len(b))
        if not more:
            raise EOFError
        b += more
    return b


def string_at(b, i):
    n, i = b[i], i + 1
    assert n < 128, "the client sends plain strings"
    if n == 127:
        shift = 0
        while True:
            n += (b[i] & 127) << shift
            shift += 7
            i += 1
            if b[i - 1] < 128:
                break
    return b[i:i + n].decode(), i + n


def h2(c):
    assert read_exact(c, 24) == b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    c.sendall(frame(4, 0, 0) + frame(6, 0, 0, b"pingpong"))
    served = 0
    while True:
        head = read_exact(c, 9)
        n, kind, flags = int.from_bytes(head[:3], "big"), head[3], head[4]
        sid = int.from_bytes(head[5:], "big")
        body = read_exact(c, n)
        if kind == 6:
            log("h2 PONG " + body.decode() if flags & 1 else "h2 PING")
        if kind != 1:
            continue
        method = {0x82: "GET", 0x83: "POST"}[body[0]]
        assert body[1] == 0x87 and body[2] == 4
        path, i = string_at(body, 3)
        assert body[i] == 1
        host, i = string_at(body, i + 1)
        assert host.startswith("localhost:"), host
        log("h2 %s %s" % (method, path))
        served += 1
        if mode == "cut" and served == 3:
            # Half an answer, a promise to answer nothing later, and gone.
            c.sendall(frame(1, 4, sid, b"\x88") + frame(0, 0, sid, b"half")
                      + frame(7, 0, 0, struct.pack(">II", sid, 0)))
            return
        reply = h2_reply(method, path, sid)
        if len(reply) < 200:            # a few bytes at a time
            for i in range(0, len(reply), 7):
                c.sendall(reply[i:i + 7])
        else:
            c.sendall(reply)


def h1(c):
    head = b""
    while b"\r\n\r\n" not in head:
        head += read_exact(c, 1)
    method, path = head.decode().split(" ")[:2]
    log("h1 %s %s" % (method, path))
    status, body = answer(method, path)
    c.sendall(b"HTTP/1.1 %d X\r\nContent-Length: %d\r\n\r\n" % (status, len(body)) + body)


def serve(raw):
    try:
        c = ctx.wrap_socket(raw, server_side=True)
        (h2 if c.selected_alpn_protocol() == "h2" else h1)(c)
        c.unwrap()
    except (EOFError, OSError):
        pass
    finally:
        raw.close()


ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(cert, key)
ctx.set_alpn_protocols(["http/1.1"] if mode == "h1" else ["h2", "http/1.1"])
listener = socket.create_server(("127.0.0.1", 0), backlog=64)
print(listener.getsockname()[1], flush=True)
while True:
    conn, _ = listener.accept()
    conn.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
