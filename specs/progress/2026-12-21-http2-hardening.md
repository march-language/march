# HTTP/2 hardening: floods, weak TLS, host checks, a fuzz target

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md`, sequencing
step 9. Open work: `specs/todos/2026-12-14-http2-server.md`.

## Limits (`runtime/march_h2_conn.c`)

Header caps, CONTINUATION caps, slots held until a handler ends, the body
budget, window arithmetic and HPACK errors were already enforced by steps 5-7.
New, each ending the connection with `GOAWAY(ENHANCE_YOUR_CALM)`:

| Event | Allowance |
|---|---|
| `RST_STREAM`, sent by the client or provoked from us | 1,000 per 30 s |
| `PRIORITY` (each new stream earns two back) | 1,000 per 30 s |
| `SETTINGS` (each can walk every stream) | 100 per 30 s |
| Empty `DATA`, `HEADERS`, `CONTINUATION` or unknown frames that end nothing | 1,000 per 30 s |
| `WINDOW_UPDATE` under 128 bytes (each answer earns two back) | 1,000 per 30 s |
| Replies the peer provoked and has not read | 1,000 waiting |

Each allowance is a leaky bucket, so a burst is fine and a sustained rate is
not. The reset numbers are nghttp2's defaults. The two "earns back" rules keep a
client that acknowledges many small answers, or prioritises many streams, from
looking like an attack. `PING` has no rate limit, only the unread-reply cap:
clients that measure bandwidth send one per round trip.

Frames for a stream we reset recently (the last 128) are dropped without another
`RST_STREAM` (RFC 9113 5.1). Before, a refused upload still arriving drew one
reset per frame, which would now count against an honest client.

## Host (`build_request`)

Two `host` fields, no host at all, or one with whitespace, `/`, `@`, `?` or `#`
reached the handler. Now 400, matching HTTP/1.1.

## TLS (`runtime/march_tls_session.c`)

`mts_alpn_select_cb` skips `h2` when the TLS 1.2 cipher is not AEAD with an
ephemeral key exchange. OpenSSL chooses the cipher before it calls ALPN, so the
client falls back to HTTP/1.1 instead of getting `INADEQUATE_SECURITY`.

## Tests

- `test/test_h2_conn.c`: ten floods, each cut at exactly its limit and not cut
  when spread out; running handlers never exceed the stream limit under reset;
  the two honest clients above.
- `test/test_h2_floods.sh`: 15 attacks on a compiled server over h2c, checking
  the answer, peak memory, and that it still serves. With the runtime from
  before this change, seven fail (every flood in the table above). CI: `h2spec`
  job.
- `test/fuzz_h2.c`, `scripts/fuzz-h2.sh`: libFuzzer with ASAN and UBSan, nightly
  for ten minutes; `@test/runtest-h2-fuzz` runs a fixed random set. It found one
  bug: `NULL + 0` in `march_hpack_decode` on an empty header block.
- `test/test_tls_session.c`: the cipher rule. h2spec: 147 of 147 over both
  transports.
