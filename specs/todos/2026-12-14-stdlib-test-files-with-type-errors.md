`[P3]` 22 stdlib test files do not typecheck (2026-12-14)

`test/test_stdlib_march.ml` used to ignore the type checker's verdict on `test/stdlib/*.march`
(`specs/progress/2026-12-14-stdlib-march-suite-ignored-type-errors.md`). It now fails a file
with a type error, except the 22 listed in `test/stdlib/typecheck-known-failures.txt`, which
run as before. `march --check test/stdlib/<file>` shows each file's errors. Grouped by first
error:

- **`==` on a type with no `Eq` impl (17).** The interpreter compares structurally, so the
  assert runs, but the program is ill-typed: `test_aho_corasick` (`List(Match)`),
  `test_authority` (`CapEntry`), `test_cluster_node` (`CnEffect`), `test_config` (`Error`),
  `test_control` (`CtlRelease`), `test_global_pid` (`Pid`), `test_global_registry` (`Names`,
  `Entry`), `test_handshake` and `test_net_kernel` (`Hello`), `test_json` (`JsonValue`),
  `test_linear_map` (`LinearMap`), `test_merkle` (`MerkleTree`), `test_node_cert`
  (`Revocation`), `test_node_send` (`Delivery`), `test_remote_call` (`CallRequest`),
  `test_swim_driver` (`WireMsg`), `test_work_dispatch` (`NodeLoad`). Fix per type: derive
  `Eq` on the stdlib type if equality is meaningful for users, or rewrite the assert as a
  `match`.
- **Calls to `@[stdlib_internal]` functions (3):** `test_node`, `test_node_queue`,
  `test_peer_registry` (`PeerRegistry.make`, `NodeQueue.start`). Decide whether stdlib test
  files may call internals, and how they say so.
- **`test_node_rpc`:** constructor `NoConnection` is ambiguous between modules; qualify it.
- **`test_ring_buf`:** a linear `RingBuf(Int)` passed through `List.fold_left`, which is generic
  in that parameter.

Done when the list file is empty (then delete it and its reader).
