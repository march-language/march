# HTTP HEAD response framing

The HTTP server now selects response framing from the original request method.
A HEAD response ends after its headers. March omits the automatic Content-Length
because the handler's result cannot establish the size of the corresponding GET
representation. It preserves an explicit Content-Length supplied by a handler.

The native thread pool and event loop carry the method's HEAD flag through
pipelined response writes, including responses flushed before Early Hints.
Both interpreter server entry points share the same HEAD-aware formatter.

Wire tests cover HEAD handlers that return empty and nonempty bodies, an explicit
representation length, a handler panic, and a GET immediately after HEAD on the
same connection. The HTTPS Early Hints test also checks a preceding HEAD response.
