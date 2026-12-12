# Remote actor messages: the send and data-read paths use Bytes (2026-12-12)

## Problem

A remote actor message (`Node.send`, `Node.enqueue`) spent most of its time
turning bytes into `List(Int)` and back. One cons cell per byte, and the frame
went through that shape several times: JSON text to list, msgpack-encoded as a
list (`NodeSend.encode_msg_schema`), framed with `List.append`
(`NetFrame.encode`), turned back into Bytes for the MAC and the socket; on the
receiving side the reverse, plus a full msgpack decode in `PeerReader.tag_of`
only to find the tag, then a second one in `decode_msg`.

Stage timings at a 16 KiB payload (compiled `--opt 2`, Linux x86-64):

| stage | µs |
|---|---:|
| `Json.to_string` | 6 |
| String to `List(Int)` | 173 |
| msgpack encode (`encode_msg_schema`) | 346 |
| `NetFrame.encode` (`List.append`) | 183 |
| `List(Int)` to Bytes (`Bytes.from_list`) | 640 |
| HMAC seal | 63 |
| HMAC open | 60 |
| Bytes to `List(Int)` | 180 |
| msgpack decode (`decode_msg`) | 343 |
| `Json.parse` | 30 |

About 1860 µs of list conversion around 160 µs of work.

## Change

Same wire bytes, so a node on either side of the change talks to the other.

- `Msgpack`: Bytes writers (`int_bytes`, `str_bytes`, `bin_header_bytes`,
  `array_header_bytes`) and cursor readers (`read_int`, `read_str`,
  `read_bin`, `read_array_header`). The readers leave the 64-bit int forms to
  `decode` (it range-checks them).
- `NodeSend.encode_msg_bytes` builds the ACTOR_MSG with one copy of the
  payload. `decode_msg_bytes` reads a well-formed ACTOR_MSG in place and hands
  anything else to `decode_msg`, so every answer and error text for an
  unusual frame is still `decode_msg`'s. `cast_schema_bytes` sends one.
- `NetFrame.encode_bytes`, `NetFrame.body_length_at`;
  `NetKernel.send_frame_bytes`, `NetKernel.recv_frame_bytes` (header and body
  by exact reads; a leftover buffer from the handshake is still honoured).
- `NodeQueue.cast_schema_bytes`. `Node.send_tagged[_schema]` and
  `Node.enqueue_tagged[_schema]` (what `Node.send` / `Node.enqueue` lower to)
  use the Bytes forms. The `List(Int)` functions stay, as wrappers.
- `ClusterNode`'s data reader (`read_data`) reads Bytes frames
  (`read_link_bytes`, `data_frame_bytes`); the control reader is unchanged. A
  frame handed to a new-epoch reader (`MoveReader`) is converted back to a
  list, which happens once per deploy.

## Result

`bench/node_send_frames.march` runs the old and new paths in one binary:
64 B 29 → 9 µs/msg, 1 KiB 172 → 61, 16 KiB 2493 → 1010 (table in
specs/benchmarks.md). Building the frame is now under 1 µs at 16 KiB.

What is left at 16 KiB is mostly `Delivery.payload` still being a
`List(Int)`: `decode_msg_bytes` builds it (~176 µs) and `Node.payload` turns
it back with `Bytes.from_list` (~650 µs). Follow-ups:
specs/todos/2026-12-12-delivery-payload-bytes.md, and a native
`Bytes.from_list` (specs/todos/2026-11-11-bytes-from-list-out-of-range.md
has the decision on its out-of-range behaviour).

## Tests

- `test/stdlib/test_node_send.march`: `encode_msg_bytes` writes the same
  bytes as `encode_msg_schema`, and `decode_msg_bytes` gives `decode_msg`'s
  answer (property tests over ints in every encoding, tags, schemas,
  payloads); 16- and 32-bit length forms; frames off the fast path (uint64
  seq, DELIVERY_FAILED, garbage, a trailing byte, a cut-short frame).
- `test/stdlib/test_msgpack.march`: each writer equals `encode`, each reader
  round-trips, and the readers answer None on a cut-short value or wrong type.
- `test/stdlib/test_net_frame.march`: `encode_bytes` equals `encode`.
- Unchanged and passing: the 36 `test/native` cluster fixtures and the
  two-node scenarios bulk, stream, stream_labelled, cluster_mux, protocol,
  restart, cluster_queue_limit, frame_tampered, hcr_remote_msg_epoch,
  cluster_sessions, fan, hosted, cert_raw_send_denied, monitor_reconnect,
  cluster_join, drain_traffic.
