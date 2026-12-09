# Per-socket FIFO WebSocket send queue, `WebSocket.send_queued`, SIMD unmask (2026-12-08)

## Why

A server that broadcasts to many WebSocket clients (Bastion's islands push one frame
to up to ~1M sockets) called `send_frame` per socket. `send_frame` writes the whole
frame before returning, parking the caller while the peer's receive window is full,
so one client that stopped reading held up the whole broadcast. Worse, the plain
ws:// descriptor is put back in blocking mode for the handler thread
(`ws_handler_thread`, march_http_evloop.c), and macOS does not honour `MSG_DONTWAIT`
on a blocking socket's `sendmsg`: the "non-blocking" write blocked the thread.

## What

- `WebSocket.send_queued(socket, frame) : Bool` (builtin `ws_send_queued(box, v,
  frame)`, `march_ws_send_queued`) never parks. It appends the frame to the socket's
  queue holding a reference to the frame's String (no copy) and, when no one is
  flushing, makes one non-blocking write pass. It returns `false` and queues nothing
  when the unwritten bytes already queued plus this frame would pass
  `MARCH_WS_SENDQ_MAX` (bytes, default 1 MiB; a frame larger than the cap is still
  taken by an empty queue), or the socket is closed.
- `send_frame` (`ws_send(box, v, frame)`, now passing the box) appends to the same
  queue and returns once its own frame is written, so frames from both calls leave in
  call order.
- The queue (`ws_sendq_t`, runtime/march_http.c) is a linked list of `{String, off,
  hdr[10], hdr_len, waiter}` under a mutex, owned by the WsSocket's handle box (its
  spare word at offset 40; aux stays 1, the borrowed mark). One writer at a time owns
  `flushing`; when bytes remain after a non-blocking pass the role goes to a lazily
  spawned daemon green task that parks on `march_sched_wait_fd(fd, 1, 0)` and drains
  the queue, batching up to 32 frames per `sendmsg`. A `send_frame` behind a flusher
  waits for its frame (parked, or on a condvar off a green thread). The flusher enters
  the box like any use, so the server's close-drain waits for it and wakes it; teardown
  (`march_ws_sock_done`) fails the queue, decref'ing every queued string and waking
  waiters. The plain ws:// fd is made `O_NONBLOCK` when the queue is created.
- wss:// keeps its path: frames go through `mts_ws_send`'s ciphertext queue as
  before (TLS record order unchanged); there `send_queued` can park like `send_frame`
  and no byte cap applies.
- `march_ws_recv` unmasks 64/16 bytes at a time with NEON (`__ARM_NEON`) or SSE2
  (`__SSE2__`); the 8-byte SWAR loop stays as the fallback and for the tail.
- `ws_send` / `ws_send_queued` borrow the box and the frame (`extern_borrow_table`).
  `ws_send` used to be classified owned with a C side that never released the
  frame, so each `send_frame` leaked one reference to it.

## Test

`bash test/test_ws_sendq.sh` (server: `test/native/ws_sendq.march`): (a) a 200-round
broadcast of a 4 KB frame to 50 reading clients and one that never reads reaches every
reader in order in well under 2 s with no refusal; (b) the non-reading socket refuses
once ~1 MiB is queued (plus kernel buffers), and filling it never parks; (c) 300
frames alternating `send_frame` / `send_queued` arrive in call order; (d) 8 tasks
sending at once while half the clients and the slow one disconnect: the server
survives and each surviving reader sees each task's frames in order. Clean under
`MARCH_SANITIZE=thread` and `MARCH_SANITIZE=1` builds (`WSQ_BIN`, `WSQ_LOG`).
