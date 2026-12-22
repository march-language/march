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
