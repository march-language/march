# A conn's address, scheme and version live on its handle (QUIC slice 5)

Plan: `specs/plans/2026-12-22-quic-layer-plan.md`, slice 5. It comes before HTTP/3
(slice 6), whose connections share one UDP descriptor.

`HttpServer.peer_addr`, `scheme` and `http_version` used to find the connection by its
TCP descriptor: `getpeername`, the TLS session registry, and a table with one byte per
descriptor. A connection without a descriptor of its own would have read `""`, `"http"`
and `"HTTP/1.1"`. For an HTTP/3 client that is a security bug: every client shares one
rate-limit bucket, and a cookie's `Secure` flag set from `scheme` is dropped.

- `march_http_conn_sock(fd, peer, tls, version)` (`runtime/march_http.c`) records the three
  on the connection's `Socket` box, in its spare word (`conn_meta_t`). It writes them once,
  before a handler can see the box, so readers take no lock. HTTP/3 will make the same box
  with its own values.
- A WebSocket's box keeps its send queue in the same spare word. Both now start with a
  `box_spare_t`, whose release function also says which of the two it is.
- The event loop takes the address from `accept()`. The thread pool asks `getpeername` once,
  before the first read.
- Builtins: `http_conn_peer`, `http_conn_is_tls` and `http_conn_version` take the `Socket`.
  `http_conn_is_h2`, the table behind it, `mts_registry_get` and `HttpServer.fd` are gone. The
  registry itself stays: `wss://` finds its session through it.
- The interpreter's box has the address too (`h_peer`).

**Changed behaviour.** A conn kept after its connection closed (in a task that writes an
access log, say) used to read `""`, `"http"` and `"HTTP/1.1"`. It now answers what was true
of its connection.

Test: `conn metadata` in `test/test_https_native.ml`: two client addresses (on Linux) over
HTTP/2 and HTTP/1.1, TLS and cleartext, on the event loop, the thread pool and the
interpreter, while the conns are live and after their connections closed and their
descriptors were reused.
