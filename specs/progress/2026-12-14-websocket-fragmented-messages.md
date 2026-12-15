`[P3]` WebSocket: a fragmented message is reassembled instead of closing the socket (2026-12-14)

Item 2 of `specs/todos/2026-11-11-websocket-select-actormsg-and-continuation-frames.md`.

Before: `march_ws_recv` (runtime/march_http.c) and the interpreter's `ws_recv_frame`
(lib/eval/eval_net.ml) had no case for opcode 0 and ignored FIN on text and binary frames.
A message sent as several frames (RFC 6455 5.4) reached the handler as its first fragment,
and the next fragment as `Close(1002, "unknown opcode")`.

Now: a text or binary frame with FIN clear starts a message. The reader keeps reading
continuation frames (opcode 0) until one has FIN set and returns the whole message as one
`TextFrame` or `BinaryFrame`.
- The 16 MiB limit applies to the whole message; over it the result is
  `Close(1009, "message too big")`.
- A Ping or Pong between fragments is read and dropped. There is no per-socket state to
  hold a half-read message, and the reader cannot write a Pong itself without racing the
  socket's send queue. Pings are not answered automatically anyway.
- A Close between fragments is returned and the partial message discarded.
- A new text or binary frame while a message is open is `Close(1002, "expected a
  continuation frame")`; a continuation with no message open is still
  `Close(1002, "unknown opcode")`.

The C header parsing moved into `ws_read_header` so both paths share the limits.

Test: `test/test_http_native.ml`, "a fragmented WebSocket message arrives as one frame"
(thread pool, event loop, interpreter). It sends "hel" + Ping + "lo " + "world", then a
fragmented binary message, then a stray continuation. With the C reassembly disabled the
thread-pool case fails with `echoed "hel", expected "hello world"`.

`ActorMsg` (item 1) is still open: the owner tied its removal to the U6 API reshape.
