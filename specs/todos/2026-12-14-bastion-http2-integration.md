`[P3]` Bastion: what must change before a Bastion app can turn HTTP/2 on

Bastion lives in its own repository (`march-language/bastion`); this file tracks
the March-side view. Items B1–B9 are in Part 2, track 2B, of
`specs/plans/http2-http3-udp-plan.md`.

B1 is urgent and independent of HTTP/2: Bastion's Depot middleware
(`lib/middleware/depot_middleware.march` there) keys its per-request Vault tables
by `HttpServer.fd(conn)`, which is `@[stdlib_internal]`, so it should not compile
on March 0.9.0 (confirm by building Bastion). On HTTP/2 the same code would let
concurrent requests on one connection overwrite each other's checked-out database
connection. The fix is in Bastion alone: key the tables by a token the middleware
puts in the conn's assigns, and remove the entries at check-in. No new March API
is needed, and `Conn` keeps its shape.

Done when a Bastion release serves its end-to-end suite over HTTP/2, including
the Depot middleware under 100 concurrent streams on one connection and a
browser WebSocket test (page over HTTP/2, socket over HTTP/1.1).
