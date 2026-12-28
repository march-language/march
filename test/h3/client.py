"""HTTP/3 requests to test/h3/server.march over aioquic, which shares no code
with ngtcp2, nghttp3 or OpenSSL.  Prints one line per check, then "done".

  client.py run PORT CA.pem          the checks that need only the server
  client.py cert PORT CA.pem         one request, with that certificate trusted
  client.py stop PORT CA.pem PID     SIGTERM while requests run
  client.py deaf PORT CA.pem         ask for 2 large answers, then 58 more, and take none
  client.py hold PORT CA.pem N SECS  N quiet connections, each used once
"""
import asyncio, os, signal, ssl, sys, time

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
                w[1] = int(dict(e.headers)[b":status"])
            elif isinstance(e, DataReceived):
                w[2] += e.data
            if e.stream_ended:
                self.waiting.pop(e.stream_id)
                w[0].set_result((w[1], bytes(w[2])))

    def start(self, path, body=None):
        """The stream and what it answers: (status, body), or (None, code) for a reset."""
        sid = self._quic.get_next_available_stream_id()
        fut = asyncio.get_running_loop().create_future()
        self.waiting[sid] = [fut, None, bytearray()]
        self.h3.send_headers(sid, [(b":method", b"GET" if body is None else b"POST"), (b":scheme", b"https"),
                                   (b":authority", b"localhost"), (b":path", path.encode())], body is None)
        if body is not None:
            self.h3.send_data(sid, body, True)
        self.transmit()
        return sid, fut

    async def get(self, path, body=None, within=30):
        return await asyncio.wait_for(self.start(path, body)[1], within)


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


async def cert(port, ca):
    async with open_(port, ca) as c:
        r = await c.get("/meta")
        check("trusted by " + os.path.basename(ca), r[0] == 200, r)


async def stop(port, ca, pid):
    async with open_(port, ca) as c, open_(port, ca) as other:
        await other.get("/meta")
        asked = [c.start(p)[1] for p in ("/slow", "/slow/big", "/big")]
        await asyncio.sleep(0.3)
        os.kill(int(pid), signal.SIGTERM)
        t = time.monotonic()
        # The loop looks for the signal once a second, and the idle limit is 2.
        code = await asyncio.wait_for(asyncio.shield(other.ended), 5)
        took = time.monotonic() - t
        check("a connection that waits for nothing is closed at once", code == 0x100 and took < 1.4, (code, took))
        r = await asyncio.wait_for(asyncio.gather(*asked), 10)
        check("requests under way are answered", [(s, len(b)) for s, b in r] == [(200, 4), (200, 4 << 20), (200, 4 << 20)],
              [(s, len(b)) for s, b in r])
        code = await asyncio.wait_for(asyncio.shield(c.ended), 5)
        check("... and then the connection is closed", code == 0x100, code)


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


asyncio.run({"run": run, "cert": cert, "stop": stop, "deaf": deaf, "hold": hold}[sys.argv[1]](*sys.argv[2:]))
print("done", flush=True)
