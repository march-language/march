# HttpServer listeners with per-listener ALPN

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md`, sequencing
step 4 (gap P2). Open work: `specs/todos/2026-12-14-http2-server.md`.

## API

- `HttpServer.listener(server, port, transport, protocols)` adds an extra
  listener on the server's plugs. `type Transport = Cleartext | Tls` and
  `type Protocol = Http1 | Http2`, most preferred first.
- `plain_listener(server, port, plugs)` is now one such listener
  (`Cleartext`, `[Http1]`, its own plugs) and may be called more than once.
- `listen` / `spawn_n` check each extra port as `IO.NetListen`, then refuse to
  start, with a message, on: more than 8 extra listeners, a port given twice
  (the main port included), an empty protocol list, a `Tls` listener with no
  `tls(...)`, and `Http2` (not served until step 5).

## Runtime

- `g_march_https.listeners[]` (`MARCH_HTTP_MAX_LISTENERS` = 8) replaces
  `plain_port`/`plain_pipeline`; new builtin `http_server_add_listener(port,
  tls, protos, pipeline)`, and `http_server_plain_listener` delegates to it.
  Protocol lists are packed 4 bits per protocol (`MTS_PROTOS`).
- Event loop: each loop thread owns one SO_REUSEPORT socket per listener;
  epoll tags listener `i` as `16 + i`. In bootstrap mode every TLS listener
  waits for a certificate, not only the main port. An extra port that fails to
  bind is reported and left; the main port failing still drops the thread.
- TLS: one `SSL_CTX` callback, `mts_alpn_select_cb`, finds the session through
  SSL ex_data and walks its listener's list in server order. No match: no ALPN
  when the list has `http/1.1`, else `no_application_protocol`. Reached from the
  always-linked HTTP code through two new `march_tls_ops_t` entries.
- Thread-pool server: still the main port plus one cleartext HTTP/1.1
  listener; anything else exits at startup telling the user to use the
  event-loop server. The interpreter refuses `http_server_add_listener`.

## Tests

- `test/test_tls_session.c` `alpn_per_listener`: ten client/listener pairings
  (preference order, no overlap, no ALPN, a malformed client list); goes red
  when the callback ignores the session's list.
- `test/test_https_native.ml`: `listeners` (main TLS, extra cleartext, extra
  TLS and `plain_listener` on one event-loop server, plus ALPN on both TLS
  ports through `openssl s_client -alpn`), `listener_refusals` (five refused
  set-ups, no port left open) and `listeners_pool_refuses`.
