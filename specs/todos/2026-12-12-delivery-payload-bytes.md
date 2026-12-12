`[P3]` `NodeSend.Delivery.payload` should be `Bytes`, not `List(Int)` (2026-12-12)

Since specs/progress/2026-12-12-node-send-bytes-path.md the remote actor-message
path carries frames as Bytes, except for the payload handed to the receiver:
`Delivery.payload` is a `List(Int)`. So every delivery pays `Bytes.to_list` in
`NodeSend.decode_msg_bytes` and then `Bytes.from_list` in `Node.payload`. At a
16 KiB payload that is ~176 + ~650 µs of the ~1010 µs per message left in
`bench/node_send_frames.march` (Linux x86-64, compiled `--opt 2`).

Changing the field type is an API change:

- stdlib readers of `d.payload`: `Node.payload`, `SessionNode` (about 20 sites:
  `decode_hello`, `decode_cancel`, the `Msgpack.decode(d.payload)` calls,
  `Early(..., Bytes.from_list(d.payload))`, which gets simpler), and the
  compiler-generated dispatch, which goes through `Node.payload`
  (`lib/desugar/desugar_remote.ml`).
- tests and fixtures that build or read a `Delivery`: `test/stdlib/test_node*.march`,
  `test/native/*loopback*.march`, several `test/two_node/*/node_*.march`.

Then `decode_msg_bytes` returns the `Bytes.slice` it already has, and
`decode_msg` (the `List(Int)` reader) converts once with `Bytes.from_list`.
