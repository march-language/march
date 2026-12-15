# HTTP server Early Hints

Handlers opt in per request with `HttpServer.send_early_hints(conn, headers)`.
The hook writes a header-only HTTP/1.1 103 and returns the conn for further
processing. Each call can carry a new set of headers. HTTP/1.0 requests
receive their final response directly.

The compiled event loop and thread pool flush earlier pipelined responses
before writing the hint over the connection's existing plain or TLS
transport. The interpreter writes through the current request's socket.
The header serializer discards malformed fields and framing headers.
