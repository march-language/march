"""Attack an h2c server with every row of the HTTP/2 security table
(specs/plans/http2-http3-udp-plan.md, "Security limits").

    python3 -I h2_floods_client.py PORT SERVER_PID

Raw sockets and HPACK literals, standard library only.  For each attack: the
server must answer the way the table says (usually GOAWAY
ENHANCE_YOUR_CALM), its memory must stay within a bound, and an ordinary
request on a new connection must still be answered.  Exit 1 on any failure.
"""
import socket, struct, subprocess, sys, threading, time

PORT, PID = int(sys.argv[1]), int(sys.argv[2])
DATA, HEADERS, PRIORITY, RST, SETTINGS, PUSH, PING, GOAWAY, WINUP, CONT = range(10)
END_STREAM, END_HEADERS = 1, 4
CALM, NO_ERROR, REFUSED = 11, 0, 7
PREFACE = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
NAMES = {None: "no GOAWAY", 0: "NO_ERROR", 1: "PROTOCOL_ERROR", 9: "COMPRESSION_ERROR", 11: "ENHANCE_YOUR_CALM"}
failures = 0


def frame(ty, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([ty, flags]) + struct.pack(">I", sid) + payload


def intp(v, bits, first=0):
    m = (1 << bits) - 1
    if v < m:
        return bytes([first | v])
    out, v = [first | m], v - m
    while v >= 128:
        out.append(v & 127 | 128)
        v >>= 7
    return bytes(out + [v])


def lit(n, v, index=False):
    n, v = n.encode(), v.encode()
    return bytes([0x40 if index else 0]) + intp(len(n), 7) + n + intp(len(v), 7) + v


def block(path="/", method="GET", extra=b""):
    return lit(":method", method) + lit(":scheme", "http") + lit(":path", path) + lit(":authority", "t") + extra


def get(sid, path="/"):
    return frame(HEADERS, END_STREAM | END_HEADERS, sid, block(path))


class Conn:
    """A client connection.  [read]: a thread reads frames as they come."""

    def __init__(self, read=True, settings=b"", preface=True):
        self.s = socket.create_connection(("127.0.0.1", PORT))
        self.s.settimeout(15)
        self.frames, self.closed, self.goaway = [], None, None
        self.t0 = time.monotonic()
        if preface:
            self.send(PREFACE + frame(SETTINGS, 0, 0, settings))
        self.reader = threading.Thread(target=self._read, daemon=True)
        if read:
            self.reader.start()

    def _read(self):
        buf = b""
        try:
            while True:
                d = self.s.recv(1 << 16)
                if not d:
                    break
                buf += d
                off = 0
                while len(buf) - off >= 9:
                    n = int.from_bytes(buf[off:off + 3], "big")
                    if len(buf) - off < 9 + n:
                        break
                    ty, sid = buf[off + 3], int.from_bytes(buf[off + 5:off + 9], "big") & 0x7FFFFFFF
                    p = buf[off + 9:off + 9 + n]
                    self.frames.append((ty, sid, p))
                    if ty == GOAWAY:
                        self.goaway = int.from_bytes(p[4:8], "big")
                    off += 9 + n
                buf = buf[off:]
        except OSError:
            pass
        self.closed = time.monotonic() - self.t0

    def send(self, b):
        """False once the server has closed (or stopped reading for 15 s)."""
        try:
            self.s.sendall(b)
            return True
        except OSError:
            return False

    def flood(self, chunks):
        for ch in chunks:
            if self.closed is not None or self.goaway is not None or not self.send(ch):
                break

    def wait(self, pred, secs=8):
        end = time.monotonic() + secs
        while time.monotonic() < end and not pred() and self.closed is None:
            time.sleep(0.01)
        return pred()

    def ended(self, secs=8):
        return self.wait(lambda: self.closed is not None, secs)

    def data(self, sid):
        return b"".join(p for t, s, p in self.frames if t == DATA and s == sid)

    def resets(self, code):
        return [s for t, s, p in self.frames if t == RST and int.from_bytes(p, "big") == code]

    def answered(self):
        return {s for t, s, _ in self.frames if t == HEADERS}

    def close(self):
        # Unblock a reader before closing under it.
        for f in (lambda: self.s.shutdown(socket.SHUT_RDWR), self.s.close):
            try:
                f()
            except OSError:
                pass


def rss_kib():
    return int(subprocess.run(["ps", "-o", "rss=", "-p", str(PID)], capture_output=True, text=True).stdout or 0)


def check(name, ok, detail=""):
    global failures
    if not ok:
        failures += 1
    print(f"  {'ok  ' if ok else 'FAIL'} {name}{': ' + detail if detail else ''}", flush=True)


def attack(name, run, mib=48):
    """[run] returns (ok, detail).  The server's peak RSS during it may pass
    what it was before by [mib]."""
    before, peak, stop = rss_kib(), [0], threading.Event()

    def sample():
        while not stop.is_set():
            peak[0] = max(peak[0], rss_kib())
            stop.wait(0.05)
    t = threading.Thread(target=sample)
    t.start()
    try:
        ok, detail = run()
    except OSError as e:
        ok, detail = False, repr(e)
    stop.set()
    t.join()
    grown = max(0, peak[0] - before) / 1024
    check(name, ok, detail)
    check(name + ": memory", grown <= mib and peak[0] > 0, f"+{grown:.0f} MiB (at most {mib})")
    c = Conn()
    try:
        c.send(get(1))
        check(name + ": still serves", c.wait(lambda: c.data(1) == b"ok"))
    finally:
        c.close()


def calm(chunks, **kw):
    """The flood must end in GOAWAY(ENHANCE_YOUR_CALM)."""
    def run():
        c = Conn(**kw)
        try:
            c.flood(chunks())
            c.wait(lambda: c.goaway is not None)
            return c.goaway == CALM, NAMES.get(c.goaway, str(c.goaway))
        finally:
            c.close()
    return run


def batches(make, n=60, per=1000):
    """[n] writes of [per] rounds each: make(i) for i = 0, 1, …"""
    for b in range(n):
        yield b"".join(make(b * per + k) for k in range(per))


def sid(i):
    return 2 * i + 1


def post_open(s, length=None):
    extra = lit("content-length", str(length)) if length is not None else b""
    return frame(HEADERS, END_HEADERS, s, block("/len", "POST", extra))


def continuation_flood():
    yield frame(HEADERS, END_STREAM, 1, block())
    piece = frame(CONT, 0, 1, lit("x-pad", "a" * 1000))
    for _ in range(200):
        yield piece * 100


def hpack_bomb():
    """A 4 KiB table entry named by one byte, 16,000 times a block: 60 MB
    decoded per 16 KiB sent."""
    c = Conn()
    try:
        big = lit("x-bomb", "b" * 3900, index=True)
        c.send(frame(HEADERS, END_STREAM | END_HEADERS, 1, block("/", "GET", big)))
        for i in range(1, 30):
            c.send(frame(HEADERS, END_STREAM | END_HEADERS, sid(i), block() + b"\xbe" * 16000))
        c.send(get(sid(30)))
        ok = c.wait(lambda: c.data(sid(30)) == b"ok" and len(c.answered()) == 31)
        refused = sum(1 for i in range(1, 30) if b"Too Large" in c.data(sid(i)))
        return ok and refused == 29 and c.goaway is None, f"{refused} of 29 answered 431, table still in step"
    finally:
        c.close()


def too_many_streams():
    c = Conn()
    try:
        c.send(b"".join(get(sid(i), "/slow") for i in range(300)))
        c.wait(lambda: len(c.answered()) + len(c.resets(REFUSED)) >= 300)
        n, r = len(c.answered()), len(c.resets(REFUSED))
        return n >= 128 and r > 0 and n + r == 300 and c.goaway is None, f"{n} answered, {r} refused"
    finally:
        c.close()


def bodies_held():
    """128 uploads that never finish: at most the 4 MiB budget is taken."""
    c = Conn()
    try:
        c.send(b"".join(post_open(sid(i)) for i in range(128)))
        for _ in range(3):
            c.flood(frame(DATA, 0, sid(i), b"x" * 16384) for i in range(128))
        c.wait(lambda: c.goaway is not None)
        return c.goaway == 3, f"GOAWAY {c.goaway} (FLOW_CONTROL_ERROR is 3) past the window"
    finally:
        c.close()


def never_reads():
    """Huge windows, 256 KiB answers, and a client that reads nothing."""
    c = Conn(read=False, settings=struct.pack(">HI", 4, 0x7FFFFFFF))
    try:
        c.s.settimeout(1)
        c.send(frame(WINUP, 0, 0, struct.pack(">I", 0x7FFF0000 - 65535)))
        for i in range(20):
            if not c.send(b"".join(get(sid(i * 100 + k), "/big") for k in range(100))):
                break
        t = time.monotonic()
        # The server must give up by itself (progress timeout, 2 s).  Reading
        # would be progress, so watch for its FIN or RST by writing.
        while time.monotonic() - t < 12:
            time.sleep(0.25)
            err = c.s.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
            try:
                c.s.send(frame(PING, 1, 0, b"\0" * 8))
            except (BlockingIOError, socket.timeout):
                pass
            except OSError as e:
                err = err or e.errno
            if err:
                return True, f"closed after {time.monotonic() - t:.1f} s"
        return False, "still open after 12 s"
    finally:
        c.close()


def zero_window():
    """The window is held at zero: the answers wait, bounded, then the
    connection is closed."""
    c = Conn(settings=struct.pack(">HI", 4, 0))
    try:
        c.send(b"".join(get(sid(i), "/big") for i in range(100)))
        ok = c.ended(12)
        return ok, f"closed after {c.closed:.1f} s" if ok else "still open after 12 s"
    finally:
        c.close()


def stalls(first):
    def run():
        c = Conn(preface=False)
        try:
            c.send(first)
            ok = c.ended(8)
            return ok, f"closed after {c.closed:.1f} s" if ok else "still open after 8 s"
        finally:
            c.close()
    return run


SELF_DEP = struct.pack(">IB", 0, 16)
ATTACKS = [
    ("rapid reset (CVE-2023-44487)",
     calm(lambda: batches(lambda i: get(sid(i), "/slow") + frame(RST, 0, sid(i), b"\0\0\0\x08"))), 48),
    ("made to reset (CVE-2025-8671)",
     calm(lambda: batches(lambda i: get(sid(i), "/slow") + frame(WINUP, 0, sid(i), b"\x7f\xff\xff\xff"))), 48),
    ("CONTINUATION flood (CVE-2024-27316)", calm(continuation_flood), 48),
    ("HPACK bomb (CVE-2019-9516)", hpack_bomb, 48),
    ("PING flood (CVE-2019-9512)",
     calm(lambda: batches(lambda i: frame(PING, 0, 0, b"\0" * 8), per=20000)), 48),
    ("SETTINGS flood (CVE-2019-9515)", calm(lambda: batches(lambda i: frame(SETTINGS, 0, 0))), 48),
    ("PRIORITY flood (CVE-2019-9513)", calm(lambda: batches(lambda i: frame(PRIORITY, 0, 1, SELF_DEP))), 48),
    ("empty DATA flood (CVE-2019-9518)",
     calm(lambda: iter([post_open(1)] + list(batches(lambda i: frame(DATA, 0, 1))))), 48),
    ("tiny WINDOW_UPDATE flood (CVE-2019-9511)",
     calm(lambda: batches(lambda i: frame(WINUP, 0, 0, b"\0\0\0\x01"))), 48),
    ("too many streams", too_many_streams, 48),
    ("bodies held open", bodies_held, 48),
    ("a client that never reads (CVE-2019-9517)", never_reads, 64),
    ("a window held at zero", zero_window, 64),
    ("a preface that stalls", stalls(PREFACE[:10]), 48),
    ("a header block that stalls",
     stalls(PREFACE + frame(SETTINGS, 0, 0) + frame(HEADERS, END_STREAM, 1, block())), 48),
]

for name, run, mib in ATTACKS:
    attack(name, run, mib)
print(f"{failures} failed")
sys.exit(1 if failures else 0)
