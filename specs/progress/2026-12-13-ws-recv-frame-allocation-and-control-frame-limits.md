# WebSocket.recv allocates as bytes arrive; control frames capped at 125

Fixed 2026-12-13, from a downstream bug report (v0.9.0 work: "WebSocket.recv
reserves up to 16 MiB of memory per read, before the frame even arrives").

`march_ws_recv` (runtime/march_http.c) read a frame's header, checked the
declared length against 16 MiB, and allocated the whole payload (a
`march_string_alloc` for text/binary, a `malloc` otherwise) before reading any
of it. A client sending only a header claiming 16 MiB cost the server 16 MiB per
connection, held until the read failed. The interpreter's reader
(`Eval_net.ws_recv_frame`) had no limit at all (`Bytes.create payload_len` on a
length a 64-bit header field supplies).

Now:

- Compiled: a text/binary payload up to `WS_PREALLOC_MAX` (64 KiB) is still read
  straight into its string; anything larger goes through `ws_recv_payload`, whose
  buffer starts at 64 KiB and doubles as it fills, so the memory a frame holds is
  at most about twice what was received. The large payload is copied into its
  string once at the end.
- A control frame (opcode >= 8) over 125 bytes or without FIN is refused
  (RFC 6455 5.5), in both readers.
- Interpreter: the same 16 MiB limit (and a negative 8-byte length) refused;
  the payload is read in 64 KiB chunks into a `Buffer`.

Test: `test/test_ws_frame_limits.sh` (CI, `ws://` job steps; `WS_INTERP=1` runs
it against the interpreter). Twenty connections that send a 16 MiB header and one
byte: `MARCH_STRING_STATS` peak_live_bytes 335956636 before, 412528 after. Also
a 200-byte Ping refused (before: accepted) and a 200 KB masked frame echoed
intact through the growing-buffer path.
