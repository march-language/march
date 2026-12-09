#!/usr/bin/env python3
"""Many-WebSocket client for test/test_ws_many.sh.

usage:
  ws_many_client.py scale PORT N SERVER_PID
      Open N WebSockets to /ws (all held open at once), send one text frame
      on each and expect it echoed, then sample the server's RSS while every
      connection is still open.  Prints `ok=<k> rss_kb=<server RSS>`.

  ws_many_client.py panic PORT N SERVER_PID
      Open N WebSockets to /ws and one to /panic.  Send a frame on /panic
      (its handler echoes it, then panics), wait, then send a frame on each
      normal one.  Prints `ok=<k> alive=<0|1> closed=<0|1>` (closed: the
      panicked connection got EOF).

Each socket binds an explicit source port from SRC_BASE (default 2000)
upward, skipping ports already in use, so N is not capped by the ~16k macOS
ephemeral range (49152-65535) or by TIME_WAIT from an earlier run.
"""
import asyncio, base64, errno, os, resource, socket, struct, subprocess, sys, time

HOST = "127.0.0.1"
SRC_BASE = int(os.environ.get("SRC_BASE", "2000"))
SRC_HI = 65535
CONC = int(os.environ.get("CONC", "256"))          # handshakes in flight
TIMEOUT = float(os.environ.get("WS_TIMEOUT", "20"))


def raise_nofile():
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    for want in (hard, 1048576, 262144, 131072, 65536):
        try:
            if want == resource.RLIM_INFINITY:
                continue
            resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))
            return
        except (ValueError, OSError):
            continue


def frame(payload, opcode=1):
    mask = os.urandom(4)
    n = len(payload)
    h = bytes([0x80 | opcode])
    if n < 126:
        h += bytes([0x80 | n])
    else:
        h += bytes([0x80 | 126]) + struct.pack(">H", n)
    return h + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))


async def read_frame(r):
    b0, b1 = await r.readexactly(2)
    n = b1 & 0x7F
    if n == 126:
        n = struct.unpack(">H", await r.readexactly(2))[0]
    elif n == 127:
        n = struct.unpack(">Q", await r.readexactly(8))[0]
    return b0 & 0x0F, await r.readexactly(n)


class Src:
    def __init__(self):
        self.next = SRC_BASE

    def take(self):
        p = self.next
        self.next += 1
        if p > SRC_HI:
            raise RuntimeError("out of explicit source ports")
        return p


class Conn:
    r = w = None

    def close(self):
        if self.w is not None:
            try:
                self.w.transport.abort()
            except Exception:
                pass


async def open_ws(port, path, src, sem):
    async with sem:
        loop = asyncio.get_running_loop()
        while True:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                s.bind((HOST, src.take()))
                s.setblocking(False)
                await asyncio.wait_for(loop.sock_connect(s, (HOST, port)), TIMEOUT)
                break
            except OSError as e:
                s.close()
                if e.errno not in (errno.EADDRINUSE, errno.EADDRNOTAVAIL):
                    raise
            except BaseException:
                s.close()
                raise
        c = Conn()
        c.r, c.w = await asyncio.open_connection(sock=s, limit=1 << 16)
        try:
            key = base64.b64encode(os.urandom(16)).decode()
            c.w.write((f"GET {path} HTTP/1.1\r\nHost: {HOST}:{port}\r\n"
                       f"Upgrade: websocket\r\nConnection: Upgrade\r\n"
                       f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
            resp = await asyncio.wait_for(c.r.readuntil(b"\r\n\r\n"), TIMEOUT)
            if b" 101 " not in resp.split(b"\r\n")[0]:
                raise RuntimeError("handshake rejected: %r" % resp[:80])
        except BaseException:
            c.close()
            raise
        return c


async def echo(c, i):
    msg = b"m-%d" % i
    c.w.write(frame(msg))
    op, body = await asyncio.wait_for(read_frame(c.r), TIMEOUT)
    if op != 1 or body != msg:
        raise RuntimeError("bad echo %r" % body[:40])


def rss_kb(pid):
    try:
        return int(subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)]).strip() or 0)
    except Exception:
        return 0


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def first_err(res):
    for r in res:
        if isinstance(r, BaseException):
            return repr(r)[:160]
    return None


async def scale(port, n, pid):
    src, sem = Src(), asyncio.Semaphore(CONC)
    t0 = time.time()
    res = await asyncio.gather(*(open_ws(port, "/ws", src, sem) for _ in range(n)),
                               return_exceptions=True)
    conns = [r for r in res if isinstance(r, Conn)]
    t1 = time.time()
    print("opened=%d/%d in %.1fs (first error: %s)" % (len(conns), n, t1 - t0, first_err(res)),
          file=sys.stderr)
    sem2 = asyncio.Semaphore(CONC * 4)

    async def one(c, i):
        async with sem2:
            await echo(c, i)

    er = await asyncio.gather(*(one(c, i) for i, c in enumerate(conns)), return_exceptions=True)
    ok = sum(1 for r in er if not isinstance(r, BaseException))
    print("echoed=%d in %.1fs (first error: %s)" % (ok, time.time() - t1, first_err(er)),
          file=sys.stderr)
    time.sleep(0.5)
    rss = rss_kb(pid)               # every connection still open
    print("ok=%d rss_kb=%d" % (ok, rss))
    for c in conns:
        c.close()


async def panic(port, n, pid):
    src, sem = Src(), asyncio.Semaphore(CONC)
    res = await asyncio.gather(*(open_ws(port, "/ws", src, sem) for _ in range(n)),
                               return_exceptions=True)
    conns = [r for r in res if isinstance(r, Conn)]
    p = await open_ws(port, "/panic", src, sem)
    try:
        await echo(p, 0)                       # echoed, then the handler panics
    except Exception as e:
        print("panic conn: %r" % e, file=sys.stderr)
    # The server must close the panicked connection: EOF (FIN), no more frames.
    closed = 0
    try:
        extra = await asyncio.wait_for(p.r.read(1), TIMEOUT)
        closed = 1 if extra == b"" else 0
        if not closed:
            print("panic conn: unexpected byte %r" % extra, file=sys.stderr)
    except Exception as e:
        print("panic conn: no FIN: %r" % e, file=sys.stderr)
    await asyncio.sleep(0.5)
    er = await asyncio.gather(*(echo(c, i) for i, c in enumerate(conns)), return_exceptions=True)
    ok = sum(1 for r in er if not isinstance(r, BaseException))
    print("ok=%d alive=%d closed=%d (first error: %s)"
          % (ok, 1 if alive(pid) else 0, closed, first_err(er)), file=sys.stderr)
    print("ok=%d alive=%d closed=%d" % (ok, 1 if alive(pid) else 0, closed))
    for c in conns + [p]:
        c.close()


def main():
    mode, port, n, pid = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
    raise_nofile()
    asyncio.run(scale(port, n, pid) if mode == "scale" else panic(port, n, pid))


if __name__ == "__main__":
    main()
