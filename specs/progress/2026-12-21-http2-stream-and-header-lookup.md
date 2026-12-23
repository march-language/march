# HTTP/2: stream and response-header lookup (2026-12-21)

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md` (steps 7 and 9, the
`perf` pass). Open work: `specs/todos/2026-12-14-http2-server.md`.

The first `perf` profile of the HTTP/2 server showed two linear searches.

- **Streams.** Each request walked the connection's stream list up to four times
  (header block, ready queue, answer, removal): about 21% of CPU at 100 streams.
  `march_h2_conn.c` now indexes streams by id (`by_id`, 64 chained buckets), and the
  list is doubly linked so removal is constant time. The API still takes a stream id,
  so an answer to a stream that is gone finds nothing, as before.
- **Response headers.** `encoder_find` compared each field with all 61 static entries,
  then the dynamic table: about 12%. The static table is now hashed by name
  (`g_static_slot`, built once), and dynamic entries carry a `name_tag`, so names are
  read only when tags match. The chosen index is the same as before.

## Measured

Linux arm64 container on a Mac, one server core, `h2load` with 64 connections, a
13-byte body, five alternating rounds; mean CPU per request. Not Arena hardware.

| Load | Before | After | |
|---|---|---|---|
| h2c, 1 stream | 4.02 us | 3.90 us | -3% |
| h2c, 32 streams | 1.26 us | 1.09 us | -14% |
| h2c, 100 streams | 1.36 us | 1.03 us | -24% |
| TLS, 32 streams | 1.37 us | 1.22 us | -11% |

## Tests

`test_h2_codec.c` compares the encoder's choice with a plain scan on 20,000 fields,
including names whose tags collide. `test_h2_conn.c` opens and answers streams in random
order with ids that share a bucket. Both also pass on the old code. h2spec `--strict`
passes 147/147 over TLS and h2c, as does the live flood test.

Not done: decoding request headers (12 to 15% of CPU), the plan's header cache.
