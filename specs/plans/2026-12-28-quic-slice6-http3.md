# QUIC slice 6: HTTP/3

**Goal:** a March `HttpServer` that also answers over HTTP/3, on the event loop, with the same handlers.

**Spec:** `2026-12-22-quic-layer-plan.md` (slice 6, "Security limits").

## Parts

Each leaves main working.

1. **The protocol engine**, `runtime/march_h3_conn.{c,h}`: one HTTP/3 connection on one `mq_conn_t`. No
   I/O, no March heap, linked by no program. *Done:* `specs/progress/2026-12-28-h3-connection-engine.md`.
2. **Hosting**, `runtime/march_h3_host.c`. *Done:* `specs/progress/2026-12-28-http3-hosting.md`. The event loop owns a
   UDP socket and a QUIC endpoint, and `HttpServer.http3()` turns it on. Hosting cannot be tried without the API,
   a certificate and a way to stop, so these came with it: `http3()`, the compile error without OpenSSL 3.5, the
   refusals at `listen` (no `tls`, the thread-pool server), the first and a renewed certificate, graceful stop.
3. **Reaching it.** Alt-Svc; the HTTP/2 end-to-end suite over HTTP/3; h3spec: done,
   `specs/progress/2026-12-28-http3-alt-svc.md`. A browser on a public host: open.

Slice 6 is done when a browser moves to HTTP/3 through Alt-Svc on a public host, the HTTP/2 end-to-end
suite passes over HTTP/3, `peer_addr` and `scheme` are checked over it, and h3spec passes with any
exception listed. The public host will be forgepm, later, on a name that does not go through its
Cloudflare Tunnel: a DNS-only record, TCP and UDP 443 open, a real certificate, OpenSSL 3.5 or later.

## Part 1: decisions

- **One set of rules for both protocols.** The checks on request fields, the request struct and the
  rules for response fields are HTTP/2's own functions (`runtime/march_h2_fields.h`). Handlers cannot
  tell the protocols apart.
- **No blocked QPACK streams.** `SETTINGS_QPACK_BLOCKED_STREAMS` is 0, so a client cannot make us hold
  requests that wait for the header table. It costs a client a few header bytes in its first round
  trip. The dynamic tables are 4,096 bytes each way.
- **Bodies wait in QUIC.** At `max_bodies`, only the oldest unfinished request is read. The rest stay in
  the engine, unread, so their windows fill and the client stops. The connection window must then hold
  every stream's (`max_streams_bidi * stream_window`), or the waiting bodies could stop the oldest.
- **A malformed request ends the connection.** RFC 9114 §4.1.2 makes it a stream error, and §8 lets us treat
  it as a connection error; nghttp3 does. Changing it means patching nghttp3. What only our own check
  refuses costs just the stream.
- **A header list over the limit is a 431**, up to 4 times the limit. Past that nghttp3 resets the
  stream.

## Part 2: decisions

- **A job belongs to a connection** (`march_mux_t`, `runtime/march_http_mux.h`), not to a TCP socket's state. HTTP/2 and
  HTTP/3 connections are both one, and share the code that starts handlers and takes answers back.
- **One loop thread for HTTP/3**, with one UDP socket, one endpoint and no TCP listener. A client that changes its
  address always reaches the endpoint that knows it, and QUIC work does not slow the TCP loops. The price is that
  one core does all transport work until slice 4's shards; handlers run on the scheduler as before.
- **No heap of deadlines in the loop.** The engine already gives one earliest deadline for all its connections.
  HTTP/3's own timeouts are seconds long, so they are looked for over all connections, when the earliest is due and
  at most every 100 ms.
- **The loop reaches HTTP/3 through a table of functions** (`runtime/march_h3_ops.h`), as it does TLS. The builtin
  behind `http3()` installs it, so a program that does not call `http3()` links no QUIC.
- **A full socket is tried again after 1 ms**, and after 20 ms without progress one datagram is dropped, as a full
  link would. QUIC sends it again.
- **A handler gets no descriptor.** The UDP socket is every client's, so the conn's `Socket` has fd -1.
- **HTTP/3's limits pass before QUIC's.** The transport's idle limit is the longest of the server's three timeouts plus
  5 s, so that a client is told why (GOAWAY, a reset) instead of finding silence. While a handler has a request, the
  server sends a keep-alive packet at least every 10 s, so a slow handler does not lose a client that waits.
- **A UDP port that cannot be opened is reported, and the server goes on without HTTP/3**, as for an extra port. The
  socket has no `SO_REUSEPORT`: a second process on the port would take a share of each client's packets.

## Limits

| Limit | Default | On reaching it | Test case |
|---|---|---|---|
| `max_header_list`, `max_header_fields` | 64 KiB, 64 | 431 | `too_large` |
| 4 times `max_header_list` | 256 KiB | stream reset, `H3_EXCESSIVE_LOAD` | `frames` |
| `max_request_bytes` | the server's | 413, before the body when its length is given | `too_large`, `length_only` |
| `max_bodies` | one request's maximum | other bodies wait | `body_budget` |
| `max_output` | 4 MiB | the host starts no handler | `client.py deaf` |
| `header_ns` | `header_timeout` | stream reset; dripping does not extend it | `timeouts` |
| `progress_ns` | `progress_timeout` | stream reset; after a stop, the connection closes | `timeouts`, `stop_unacked`, `client.py run` |
| `idle_ns` | `idle_timeout` | GOAWAY, then close | `timeouts`, `client.py run` |
| the engine's `max_resets` | 1,000 per 30 s | the connection closes | `rapid_reset` |
| the engine's `max_streams_bidi` | 100 | the client waits | `load` |

## Review focus

- `stream_settle`: a stream leaves both our table and nghttp3's once, and not while a handler has it.
- No nghttp3 call that closes a stream runs inside an nghttp3 callback.
