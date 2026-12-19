# HTTP/2 codec (HPACK + frames) and the listen backlog

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md`, sequencing
step 2 (codec only) and gap P6. Open work: `specs/todos/2026-12-14-http2-server.md`.

## Codec

- `runtime/march_hpack.{c,h}`: RFC 7541 decoder and encoder, each with its own
  dynamic table (a power-of-two ring; one allocation per entry).
  - Huffman decoding is canonical (first code, count and offset per length),
    built once from the generated table; tails of up to 7 one bits are padding,
    anything else must be a whole code, and EOS inside a string is an error.
  - Over the caller's header-list limits the decoder stops emitting but keeps
    decoding and inserting (`MARCH_HPACK_OVER_LIMIT`), so a `431` does not
    desynchronise the table. A literal whose indexed name lives in the entry its
    own insertion evicts copies the name first.
  - The encoder emits pending size updates (smallest, then final) at block
    start, skips indexing values over 512 bytes, honours never-indexed, and
    breaks Huffman/plain ties toward Huffman, which reproduces RFC 7541 C.6
    byte for byte.
- `runtime/march_hpack_tables.h` and `test/hpack_rfc7541_vectors.h` are
  generated from the RFC text by `scripts/gen-hpack-tables.py` (checks the
  text's sha256, that the code has 257 symbols, is canonical, and that EOS is
  30 ones; `--vectors` writes the Appendix C examples).
- `runtime/march_h2_frame.{c,h}`: RFC 9113 frame header, `march_h2_parse_frame`
  (per-type length, stream-id, padding, self-dependency, SETTINGS value and
  zero-increment rules, each classed as a stream or connection error with its
  code; unknown types ignored), and writers for SETTINGS/ACK, PING, GOAWAY,
  RST_STREAM, WINDOW_UPDATE, HEADERS + CONTINUATION and DATA splitting.
- Both are `unit-test-only` in `runtime/sources.list`: no program links them
  until the connection layer exists.

## Tests

`test/test_h2_codec.c`, dune rule `test_h2_codec_runner` (runtest alias):
67,355 checks.

- All 17 RFC 7541 Appendix C examples decoded (fields, every table entry's
  size, table size) and re-encoded to the RFC's exact bytes.
- C.1 integers plus edge values at every prefix width; overflow, zero-group
  padding and truncation refused.
- Huffman: every byte alone and all 256 together; EOS, over-long and non-ones
  padding refused; output capacity respected.
- Decoder rules: index 0 and out of range, strings past the block, size updates
  after a field or above the setting, a mandatory update after lowering the
  setting, an entry larger than the table, the evict-own-name case, both list
  limits keeping the table in step, a callback stop.
- Frames: each type's error class and code, writer round trips, HEADERS +
  CONTINUATION and DATA splits.
- 3,000 random encode/decode round trips with random table-size changes (the
  two tables must match after every block) and 20,000 mutated or random blocks
  and frame headers.

Clean under ASAN + UBSan (gcc, Linux arm64 in Docker) and UBSan on macOS;
UBSan found `NULL + 0` in `march_h2_write_data` for an empty body, fixed.
macOS ASAN hangs in its own start-up here, before any test code.

Not done: a libFuzzer target and the `hpack-test-case` corpus.

## P6 listen backlog

`MARCH_HTTP_LISTEN_BACKLOG` (65535, in `runtime/march_http_internal.h`) replaces
`listen(fd, 1024)` in `march_http.c` and `march_http_evloop.c`. The kernel
clamps it to `somaxconn`. Not measured under load on Linux.
