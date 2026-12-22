# `[P2]` `HttpClient` leaves a non-default port out of the `Host` header (2026-12-22)

Every caller of `http_serialize_request` in `stdlib/http_transport.march` passes `Http.host(req)`, and
both serializers write it as is, so a request for `http://127.0.0.1:8080/x` sends
`Host: 127.0.0.1`. RFC 9110 section 7.2 wants `Host: 127.0.0.1:8080` when the port is not the
scheme's default. A server that picks a virtual host by port, or builds absolute URLs (a redirect's
`Location`) from `Host`, gets the wrong one. Found by reading while fixing
`specs/progress/2026-12-22-http-client-relative-redirect.md`.

Fix: pass `host:port` when the port is set and is not 80 for http or 443 for https, in
`request_plain`, `request_https`, `request_on` and the streaming path. Check that a `Host` header the
caller set is not sent twice: the serializer writes its own first and then every header.

## Fixed (2026-12-22)

Reproduced against a local server on port 18731, interpreted and compiled: every request said
`Host: 127.0.0.1`, and one with a `Host` header of its own carried two or three `Host` lines, which
RFC 9112 section 3.2 tells a server to answer with 400.

- `Http.host_header(req)` gives the value: the host, and `:port` when the port is not the scheme's
  default. `[::1]` keeps its brackets. `request`, `request_on`, `stream_request_on`, `simple_get` and
  the browser path's field checks all use it; `Tls.https_get` and `forge`'s registry client follow the
  same rule for their own requests.
- Both serializers (`runtime/march_http.c`, `lib/eval/eval_builtins.ml`) write one `Host` line: the
  caller's first `Host` header if there is one, else the argument.
- `HttpClient.hc_redirect_request` drops a caller's `Host` when the redirect changes origin, so the
  new server gets its own. On the same origin it is kept.

There is no WebSocket client and no proxy support, so nothing else writes a `Host` line. In the
browser build the engine sets it.

Tests: `Host` in `test/native/http_redirect_resolves_location.march` (live, compiled); `port`, `v6`,
`userhost` and `badhost` in `test_codegen`'s `test_http_serialize_injection_parity`; `host_header` in
`test_http.march`; a caller's `Host` across redirects in `test_http_client.march`; `host_value` in
`forge/tasks/test_registry.march`. The registry client was also run against the local server.
