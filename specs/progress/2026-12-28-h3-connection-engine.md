# HTTP/3: the connection engine

Plan: `specs/plans/2026-12-28-quic-slice6-http3.md`, part 1. No March program links it yet.

- `runtime/march_h3_conn.{c,h}`: one HTTP/3 server connection on the QUIC engine and nghttp3. It takes
  and gives the same requests and responses as `march_h2_conn`.
- `runtime/march_h2_fields.h`: the header checks HTTP/2 and HTTP/3 share, moved out of
  `march_h2_conn.c`'s private functions. A request's `stream_id` is now 64 bits wide.
- `runtime/third_party/nghttp3`: v1.20.0, unmodified, by `scripts/vendor-nghttp3.sh`.
- `test/test_h3_conn.c`, `scripts/quic-tls-test.sh --h3`, `@test/runtest-h3-conn`, the `quic-tls` CI job:
  nghttp3's client, and requests made by hand, on the QUIC engine's simulated network.

What the tests found: nghttp3 ends the whole connection when a request stream ends with nothing on it.
We now refuse that stream alone, with `H3_REQUEST_INCOMPLETE`.

Results on Linux x86-64 with OpenSSL 3.5.4: every case under ASAN and UBSan; 200 requests on each of 100
lossy seeds. The code was broken on purpose in 20 ways. The tests catch 19; the other changes nothing. Not
tried on macOS, and not against another HTTP/3 implementation: nghttp3 is on both sides.
