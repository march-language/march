"""The other end of test/quic/peer.march, over aioquic: an implementation that
shares no code with ngtcp2 (its TLS is its own too).

  peer.py server CERT KEY        prints "port N", serves one connection
  peer.py client PORT CA.pem     prints one line per check
"""
import asyncio, ssl, sys

from aioquic.asyncio import QuicConnectionProtocol, connect, serve
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import ConnectionTerminated, StreamDataReceived


def say(*words):
    print(*words, flush=True)


class Echo(QuicConnectionProtocol):
    """Echoes a two-way stream; answers a one-way stream on a new one."""

    over = None

    def quic_event_received(self, event):
        if isinstance(event, StreamDataReceived):
            sid = event.stream_id
            if sid & 2:
                self.held = getattr(self, "held", {})
                self.held[sid] = self.held.get(sid, b"") + event.data
                if not event.end_stream:
                    return
                sid, data = self._quic.get_next_available_stream_id(True), self.held.pop(sid)
            else:
                data = event.data
            self._quic.send_stream_data(sid, data, event.end_stream)
            self.transmit()
        elif isinstance(event, ConnectionTerminated):
            say("ended", event.error_code, event.reason_phrase)
            Echo.over.set_result(None)


async def server(cert, key):
    Echo.over = asyncio.get_running_loop().create_future()
    config = QuicConfiguration(is_client=False, alpn_protocols=["echo"])
    config.load_cert_chain(cert, key)
    s = await serve("127.0.0.1", 0, configuration=config, create_protocol=Echo)
    say("port", s._transport.get_extra_info("sockname")[1])
    await asyncio.wait_for(Echo.over, 40)
    s.close()


async def client(port, ca):
    config = QuicConfiguration(is_client=True, alpn_protocols=["echo"], server_name="localhost")
    config.load_verify_locations(ca)
    config.verify_mode = ssl.CERT_REQUIRED
    back = asyncio.get_running_loop().create_future()
    async with connect("127.0.0.1", int(port), configuration=config,
                       stream_handler=lambda r, w: back.set_result(r)) as c:

        async def there_and_back(data):
            r, w = await c.create_stream()

            async def send():
                w.write(data)
                w.write_eof()

            _, got = await asyncio.gather(send(), r.read())
            return got == data

        def check(name, good):
            say("ok" if good else "FAIL", name)

        check("3 MB there and back", await asyncio.wait_for(there_and_back(b"0123456789" * 300000), 30))
        many = await asyncio.wait_for(asyncio.gather(*(there_and_back(b"%d" % i * 5000) for i in range(50))), 30)
        check("50 streams at once", all(many))
        _, w = await c.create_stream(is_unidirectional=True)
        w.write(b"one way")
        w.write_eof()
        check("one way and back", await (await asyncio.wait_for(back, 10)).read() == b"one way")
        c.close(error_code=17, reason_phrase="thanks")
        await c.wait_closed()


asyncio.run({"server": server, "client": client}[sys.argv[1]](*sys.argv[2:]))
