# HTTP/3 on the event loop: `HttpServer.http3()`

Plan: `specs/plans/2026-12-28-quic-slice6-http3.md`, part 2, with the decisions and the limits. A March server
answers over HTTP/3 with the same plugs. Browsers do not find it yet: Alt-Svc is part 3.

- `runtime/march_h3_host.c`: the UDP socket, the QUIC endpoint, a connection's life, certificates, stopping. The
  event loop calls it through `runtime/march_h3_ops.h`.
- `runtime/march_http_mux.h`: what a job belongs to. HTTP/2's and HTTP/3's connections are both one.
- `runtime/march_quic_sock.{c,h}`: the UDP code of `march_quic.c`, moved out so that both hosts use it.
- `HttpServer.http3(server)`, the builtin `http_server_set_http3`, and an archive (`h3_archive`, `bin/stage_backend.ml`)
  that only a program calling it links.
- `mq_conn_keep_alive`, `mq_endpoint_set_server_ctx` and `max_send_growth` in the QUIC engine.
- `scripts/http3-test.sh`, `test/h3/`: a March server, and aioquic as the client. CI's `quic-march` job runs it, also
  under ASAN and UBSan.

What the tests and measurements found:

- **A stream's send buffer was fixed at 256 KiB**, and that is all that can be sent in a round trip. With
  `max_send_growth` it follows the congestion window, up to 8 MiB. `Quic` keeps the fixed buffer that its
  `max_send_buffer` promises.
- An event-loop thread that ended did not free the connection states it had kept for reuse.

Known, and the same over HTTP/2: the 4 MiB limit on waiting output is looked at before a batch of handlers starts, and
a batch is up to 32 requests. So one client can have up to 32 answers made at once, whatever their size.

Downloads of 4 MB one after the other, from a client in C that holds back what arrives to make the round trip long
(Linux x86-64, loopback, a machine busy with other work):

| Round trip | Fixed buffer | Growing | Growing, waits of the loop in ns instead of ms |
|---|---|---|---|
| 20 ms | 86 Mbit/s | 640 | 660 |
| 100 ms | 16 Mbit/s | 129 | 146 |

So rounding the loop's waits up to 1 ms costs 3% and 12% here. The finer deadlines stay in slice 4.

Not tried: macOS, `--static`, a browser, a real network.
