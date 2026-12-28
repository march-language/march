# QUIC slice 6: HTTP/3

**Goal:** a March `HttpServer` that also answers over HTTP/3, on the event loop, with the same handlers.

**Spec:** `2026-12-22-quic-layer-plan.md` (slice 6, "Security limits").

## Parts

Each leaves main working.

1. **The protocol engine**, `runtime/march_h3_conn.{c,h}`: one HTTP/3 connection on one `mq_conn_t`. No
   I/O, no March heap, linked by no program. *Done:* `specs/progress/2026-12-28-h3-connection-engine.md`.
2. **Hosting.** The event loop owns a UDP socket and a QUIC endpoint.
   - A job's owner becomes "an HTTP/2 or HTTP/3 connection", not one TCP socket's state.
   - QUIC connections get a min-heap of deadlines for each loop. The timing wheel ticks every 32 ms, too coarse for
     loss recovery and pacing. Measure pacing here; take slice 4's finer deadlines if 1 ms hurts.
   - The event loop is always linked and OpenSSL is not, so it reaches HTTP/3 through a table of
     functions, as it does TLS (`g_march_tls_ops`).
   - `march_h3_conn.c` moves from `unit-test-only` to a linked role in `runtime/sources.list`.
3. **The API.** `HttpServer.http3()`, Alt-Svc, certificate reload, graceful stop, and a compile error
   without OpenSSL 3.5. `http3()` without `tls`, or on the thread-pool server, is refused at `listen`.

Slice 6 is done when a browser moves to HTTP/3 through Alt-Svc on a public host, the HTTP/2 end-to-end
suite passes over HTTP/3, `peer_addr` and `scheme` are checked over it, and h3spec passes with any
exception listed. The public host is still to be named.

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

## Limits

| Limit | Default | On reaching it | Test case |
|---|---|---|---|
| `max_header_list`, `max_header_fields` | 64 KiB, 64 | 431 | `too_large` |
| 4 times `max_header_list` | 256 KiB | stream reset, `H3_EXCESSIVE_LOAD` | `frames` |
| `max_request_bytes` | the server's | 413, before the body when its length is given | `too_large`, `length_only` |
| `max_bodies` | one request's maximum | other bodies wait | `body_budget` |
| `max_output` | 4 MiB | the host starts no handler | none yet: the host is part 2 |
| `header_ns` | off; part 2 sets it | stream reset; dripping does not extend it | `timeouts` |
| `progress_ns` | off; part 2 sets it | stream reset; after a stop, the connection closes | `timeouts`, `stop_unacked` |
| `idle_ns` | off; part 2 sets it | GOAWAY, then close | `timeouts` |
| the engine's `max_resets` | 1,000 per 30 s | the connection closes | `rapid_reset` |
| the engine's `max_streams_bidi` | 100 | the client waits | `load` |

## Review focus

- `stream_settle`: a stream leaves both our table and nghttp3's once, and not while a handler has it.
- No nghttp3 call that closes a stream runs inside an nghttp3 callback.
