# HTTP/2: reusing header blocks, fewer allocations

Date: 2026-12-22. Step 7 of `specs/plans/http2-http3-udp-plan.md`, after
`2026-12-21` stream and header-table lookup.

- **Requests.** `march_h2_conn` keeps the last 4 header blocks (up to 4 KiB) with what they
  decoded to, a refcounted `march_h2_head_t`. The key is the block without its literal `:path`
  plus the HPACK table's `gen`, which every insertion, eviction or resize bumps. Only blocks
  that leave the table alone qualify (`march_hpack_block_stable`). On a hit only the path is
  decoded; anything unusual falls back to the full decode, so errors are the same.
- **The Conn.** `march_conn_from_h2` hangs the method atom, header list and last path's values on
  the head (`user`/`user_free`) and shares them. The head holds its own reference, so a handler
  never sees them uniquely owned; counts are atomic because handlers release on other threads.
- **Responses.** Same idea for the encoded block of the fields that repeat, keyed by status,
  those fields and the encoder table's `gen`. Per-response fields follow, unindexed.
- **Allocations.** DATA is framed straight from the handler's body; only what the windows hold
  back is copied. Streams, requests (paths up to 192 bytes inline) and jobs come from
  per-thread free lists, off under ASAN. March objects are still allocated one by one: each is
  freed on its own by its reference count, so they cannot share one block.

`march_h2_config_t.no_reuse` turns reuse off. `t_reuse_is_invisible` gives the same bytes to a
connection with it and one without and requires equal requests and output.

Measured in Linux arm64 Docker on a Mac, h2c, one core, CPU per request: hello m100 1.15 -> 0.53 us,
m1 5.4 -> 4.3 us; the same handler through Bastion's router m100 1.35 -> 0.73 us.
