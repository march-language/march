"""HTTP/3 requests to test/h3/server.march over aioquic, which shares no code
with ngtcp2, nghttp3 or OpenSSL.  Prints one line per check, then "done".

  client.py run PORT CA.pem          the checks that need only the server
  client.py same PORT CA.pem         test_https_native.ml's HTTP/2 checks, over HTTP/3
  client.py swap PORT CA.pem NEW.pem KEY.pem DIR
                                     NEW installed as DIR's certificate, under open connections
  client.py cert PORT CA.pem         one request, with that certificate trusted
  client.py stop PORT CA.pem PID     SIGTERM while requests run
  client.py deaf PORT CA.pem         ask for 2 large answers, then 58 more, and take none
  client.py hold PORT CA.pem N SECS  N quiet connections, each used once
"""
import asyncio, gzip, os, shutil, signal, ssl, sys, time

from aioquic.asyncio import QuicConnectionProtocol, connect
from aioquic.h3.connection import H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StreamReset


def check(name, good, got=""):
    print("ok" if good else "FAIL", name, "" if good else repr(got)[:300], flush=True)


class Client(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h3 = H3Connection(self._quic)
        self.waiting = {}
        self.headers = {}             # of each stream's answer
        self.order = []               # streams, as their answers ended
        self.ended = asyncio.get_running_loop().create_future()

    def quic_event_received(self, event):
        if isinstance(event, ConnectionTerminated):
            if not self.ended.done():
                self.ended.set_result(event.error_code)
            for fut, *_ in self.waiting.values():
                if not fut.done():
                    fut.set_exception(ConnectionError(f"closed: {event.error_code:#x} {event.reason_phrase}"))
        if isinstance(event, StreamReset) and event.stream_id in self.waiting:
            self.waiting.pop(event.stream_id)[0].set_result((None, event.error_code))
        for e in self.h3.handle_event(event):
            if e.stream_id not in self.waiting:
                continue
            w = self.waiting[e.stream_id]
            if isinstance(e, HeadersReceived):
                self.headers[e.stream_id] = dict(e.headers)
                w[1] = int(dict(e.headers)[b":status"])
            elif isinstance(e, DataReceived):
                w[2] += e.data
            if e.stream_ended:
                self.order.append(e.stream_id)
                self.waiting.pop(e.stream_id)
                w[0].set_result((w[1], bytes(w[2])))

    def start(self, path, body=None, more=()):
        """The stream and what it answers: (status, body), or (None, code) for a reset."""
        sid = self._quic.get_next_available_stream_id()
        fut = asyncio.get_running_loop().create_future()
        self.waiting[sid] = [fut, None, bytearray()]
        self.h3.send_headers(sid, [(b":method", b"GET" if body is None else b"POST"), (b":scheme", b"https"),
                                   (b":authority", b"localhost"), (b":path", path.encode()), *more], body is None)
        if body is not None:
            self.h3.send_data(sid, body, True)
        self.transmit()
        return sid, fut

    async def get(self, path, body=None, within=30):
        return await asyncio.wait_for(self.start(path, body)[1], within)

    async def full(self, path, more=()):
        sid, fut = self.start(path, None, more)
        r = await asyncio.wait_for(fut, 30)
        return r[0], self.headers.get(sid, {}), r[1]


def open_(port, ca, **more):
    config = QuicConfiguration(is_client=True, alpn_protocols=["h3"], server_name="localhost", **more)
    config.load_verify_locations(ca)
    config.verify_mode = ssl.CERT_REQUIRED
    return connect("127.0.0.1", int(port), configuration=config, create_protocol=Client)


async def run(port, ca):
    async with open_(port, ca) as c:
        r = await c.get("/meta")
        check("version, scheme and address", r == (200, b"HTTP/3 https 127.0.0.1"), r)
        r = await c.get("/meta/slow")
        check("... and to a handler that parked", r == (200, b"HTTP/3 https 127.0.0.1"), r)
        body = bytes(range(97, 123)) * 120000
        r = await c.get("/echo", body)
        check("3 MB there and back", r == (200, body), (r[0], len(r[1])))
        r = await c.get("/big")
        check("a 4 MB answer", r == (200, b"0123456789abcdef" * 262144), (r[0], len(r[1])))
        r = await c.get("/nowhere")
        check("404", r == (404, b"nothing here"), r)
        r = await c.get("/boom")
        check("a handler that panics is a 500", r[0] == 500, r)

        t = time.monotonic()
        slow = [c.start("/slow")[1] for _ in range(3)]
        fast = await asyncio.gather(*(c.get("/echo", b"%d" % i) for i in range(60)))
        took = time.monotonic() - t
        check("60 answers pass 3 slow handlers", took < 1.2 and fast == [(200, b"%d" % i) for i in range(60)], took)
        r = await asyncio.gather(*slow)
        check("... which then answer", r == [(200, b"slow")] * 3 and time.monotonic() - t < 3, r)

        # A request given up while its handler runs costs the others nothing.
        sid, _ = c.start("/slow")
        await asyncio.sleep(0.2)
        c._quic.reset_stream(sid, 0x10C)
        c._quic.stop_stream(sid, 0x10C)
        c.waiting.pop(sid)
        c.transmit()
        r = await c.get("/slow")
        check("a cancelled request", r == (200, b"slow"), r)

        # The answer is lost and the client owes nothing: the server has to send it
        # again by its own clock.
        worst = 0
        real = c.datagram_received
        for _ in range(5):
            t = time.monotonic()
            fut = c.start("/meta/slow")[1]
            await asyncio.sleep(0.03)       # the request is acknowledged; the answer comes after 50 ms
            c.datagram_received = lambda data, addr: None
            await asyncio.sleep(0.05)
            c.datagram_received = real
            r = await asyncio.wait_for(fut, 10)
            worst = max(worst, time.monotonic() - t)
        check("a lost answer is sent again soon", r[0] == 200 and worst < 0.6, worst)

        # A new port, as after a NAT forgot the old one.
        old = c._transport
        await asyncio.get_running_loop().create_datagram_endpoint(lambda: c, local_addr=(old.get_extra_info("sockname")[0], 0))
        r = await c.get("/echo", b"moved")
        old.close()
        r2 = await c.get("/big")
        check("a client that changes its port", r == (200, b"moved") and r2[0] == 200 and len(r2[1]) == 4 << 20, r)

    async def many(n):
        async with open_(port, ca) as c:
            return all([await c.get("/echo", b"%d" % i) == (200, b"%d" % i) for i in range(n)])

    r = await asyncio.gather(*(many(40) for _ in range(20)))
    check("20 connections of 40 requests", all(r), r)

    async def quiet():
        # Nothing but the server keeps it alive: longer than it lets a silent one live.
        async with open_(port, ca, idle_timeout=60.0) as c:
            r = await c.get("/slower")
            check("a handler slower than the idle limit", r == (200, b"slower"), r)

    async def idle():
        async with open_(port, ca) as c:
            await c.get("/meta")
            t = time.monotonic()
            code = await asyncio.wait_for(asyncio.shield(c.ended), 10)
            took = time.monotonic() - t
            check("an idle connection is closed, with H3_NO_ERROR", code == 0x100 and 1.5 < took < 4, (code, took))

    async def stalled():
        async with open_(port, ca) as c:
            sid = c._quic.get_next_available_stream_id()
            fut = asyncio.get_running_loop().create_future()
            c.waiting[sid] = [fut, None, bytearray()]
            c.h3.send_headers(sid, [(b":method", b"POST"), (b":scheme", b"https"), (b":authority", b"localhost"),
                                    (b":path", b"/echo"), (b"content-length", b"10")], False)
            c.h3.send_data(sid, b"12345", False)
            c.transmit()
            r = await asyncio.wait_for(fut, 10)
            check("a body that stops coming", r[0] is None or r[0] == 408, r)

    await asyncio.gather(quiet(), idle(), stalled())


async def same(port, ca):
    async with open_(port, ca) as c:
        r = await c.full("/hdr", [(b"x-probe", b"seen")])
        check("a header each way", (r[0], r[1].get(b"x-answer"), r[2]) == (200, b"yes", b"hdr:seen"), r)
        check("no Alt-Svc over HTTP/3", b"alt-svc" not in r[1], r)
        r = [(await c.get(p))[0] for p in ("/boom", "/meta")]
        check("a panic costs its own stream only", r == [500, 200], r)
        body = bytes((i * 7919 + i // 256) & 255 for i in range(65536))
        r = await c.get("/echo", body)
        check("every byte value, there and back", r == (200, body), (r[0], len(r[1])))

        s, h, b = await c.full("/static/app.css")
        check("a static file", (s, h.get(b"content-type"), h.get(b"vary"), b) ==
              (200, b"text/css", b"accept-encoding", b"body { color: red }"), (s, h, b))
        s, h, b = await c.full("/static/app.css", [(b"accept-encoding", b"br")])
        check("... and its brotli copy", (s, h.get(b"content-encoding"), b) == (200, b"br", b"BROTLI-COPY"), (s, h, b))
        s, h, b = await c.full("/json", [(b"accept-encoding", b"gzip")])
        check("compressed JSON", s == 200 and h.get(b"content-encoding") == b"gzip"
              and gzip.decompress(b) == b'{"id":1,"name":"march"},' * 100, (s, h, len(b)))

        # 32 requests in one go make one job.  The first parks, and the others are
        # taken back from it and answered.
        c.order.clear()
        t = time.monotonic()
        slow, slowed = c.start("/slow")
        rest = [c.start("/meta")[1] for _ in range(31)]
        r = await asyncio.gather(*rest)
        took = time.monotonic() - t
        await slowed
        check("31 requests behind a slow one, sent with it", took < 1 and len(r) == 31 and c.order[-1] == slow, (took, c.order))
        c.order.clear()
        slow, slowed = c.start("/slow")
        await asyncio.sleep(0.3)
        late = [c.start(p, b)[0] for p, b in (("/meta", None), ("/echo", b"x"))]
        await slowed
        check("later requests overtake a slow one", sorted(c.order[:2]) == late and c.order[2:] == [slow], c.order)

        gone = open_(port, ca)
        g = await gone.__aenter__()
        for _ in range(3):
            g.start("/slow")
        await asyncio.sleep(0.3)
        await gone.__aexit__(None, None, None)
        await asyncio.sleep(1.6)                # its handlers come back to nobody
    async with open_(port, ca) as c:
        r = await c.get("/meta")
        check("a client that left while its handlers ran", r[0] == 200, r)


async def swap(port, ca, new, key, into):
    async with open_(port, ca) as quiet, open_(port, ca) as busy:
        await quiet.get("/meta")
        held = busy.start("/held")[1]           # 4 s
        await asyncio.sleep(0.2)
        for src, name in (key, "live-key.pem"), (new, "live-cert.pem"):
            shutil.copy(src, os.path.join(into, name + ".new"))
            os.replace(os.path.join(into, name + ".new"), os.path.join(into, name))
        for _ in range(12):
            await asyncio.sleep(0.25)
            await quiet.get("/meta")
        async with open_(port, new) as c:
            r = await c.get("/meta")
            check("a new connection gets the new certificate", r[0] == 200, r)
        r = await quiet.get("/meta")
        check("a connection from before it goes on", r[0] == 200, r)
        r = await asyncio.wait_for(held, 10)
        check("... and one whose handler was running", r == (200, b"held"), r)


async def roam(port, ca):
    """Clients whose address changes while they download.  The server has several
    threads, and the kernel picks one by the address."""
    want = b"0123456789abcdef" * 262144
    moves = 0

    async def one():
        nonlocal moves
        async with open_(port, ca) as c:
            for _ in range(4):
                answer = c.start("/big")[1]
                small = []
                for _ in range(2):
                    await asyncio.sleep(0.05)
                    old = c._transport
                    await asyncio.get_running_loop().create_datagram_endpoint(lambda: c, local_addr=(old.get_extra_info("sockname")[0], 0))
                    old.close()
                    c._quic.change_connection_id()      # as a phone does on a new network
                    moves += not answer.done()
                    small.append(c.start("/echo", b"%d" % moves)[1])
                    c.transmit()
                r = await asyncio.wait_for(answer, 30)
                if r != (200, want) or [(await asyncio.wait_for(f, 30))[0] for f in small] != [200, 200]:
                    return (r[0], len(r[1]))
            return c.ended.done()

    r = await asyncio.gather(*(one() for _ in range(4)))
    check("clients that move while they download", r == [False] * 4 and moves >= 16, (r, moves))


async def cert(port, ca):
    async with open_(port, ca) as c:
        r = await c.get("/meta")
        check("trusted by " + os.path.basename(ca), r[0] == 200, r)


async def stop(port, ca, pid):
    async with open_(port, ca) as c, open_(port, ca) as other, open_(port, ca) as stuck:
        await other.get("/meta")
        await stuck.get("/meta")
        stuck.start("/big")
        stuck.datagram_received = lambda data, addr: None       # it takes none of it
        asked = [c.start(p)[1] for p in ("/slow", "/slow/big", "/big")]
        await asyncio.sleep(0.3)
        os.kill(int(pid), signal.SIGTERM)
        t = time.monotonic()
        # The loop looks for the signal once a second, and the idle limit is 2.
        code = await asyncio.wait_for(asyncio.shield(other.ended), 5)
        took = time.monotonic() - t
        check("a connection that waits for nothing is closed at once", code == 0x100 and took < 1.4, (code, took))
        c.h3._received_goaway_id = None         # aioquic would not send it
        r = await asyncio.wait_for(c.start("/meta")[1], 5)
        check("a request after GOAWAY is refused", r == (None, 0x10B), r)
        r = await asyncio.wait_for(asyncio.gather(*asked), 10)
        check("requests under way are answered", [(s, len(b)) for s, b in r] == [(200, 4), (200, 4 << 20), (200, 4 << 20)],
              [(s, len(b)) for s, b in r])
        code = await asyncio.wait_for(asyncio.shield(c.ended), 5)
        check("... and then the connection is closed", code == 0x100, code)
        print("done", flush=True)
        os._exit(0)                             # no goodbye from the stuck one


async def deaf(port, ca):
    async with open_(port, ca) as c:
        await c.get("/meta")
        c.datagram_received = lambda data, addr: None
        # Gone before the progress limit (2 s) drops the first answers and makes room.
        for n in 2, 58:
            for _ in range(n):
                c.start("/big")
            c.transmit()
            await asyncio.sleep(0.7)
        c._transport.abort()
        print("done", flush=True)
        os._exit(0)


async def hold(port, ca, n, secs):
    async def one():
        async with open_(port, ca) as c:
            await c.get("/meta")
            ready.release()
            # Requests with a handler: nothing times out, and nothing should run.
            await c.get("/held")

    ready = asyncio.Semaphore(0)
    jobs = [asyncio.ensure_future(one()) for _ in range(int(n))]
    for _ in jobs:
        await asyncio.wait_for(ready.acquire(), 20)
    print("ready", flush=True)
    await asyncio.sleep(float(secs))
    for j in jobs:
        j.cancel()
    os._exit(0)


asyncio.run({"run": run, "same": same, "swap": swap, "cert": cert, "roam": roam, "stop": stop, "deaf": deaf, "hold": hold}[sys.argv[1]](*sys.argv[2:]))
print("done", flush=True)
