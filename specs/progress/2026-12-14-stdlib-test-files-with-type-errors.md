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

## Fixed 2026-12-14

Decisions (owner): derive `Eq` on the stdlib types; allow stdlib tests to call internals for now.

- **`derive Eq` on 26 stdlib types:** `AhoCorasick.Match`, `Authority.Arg` / `CapEntry` /
  `Layer`, `ClusterLoad.NodeLoad`, `ClusterNode.NodeInfo` / `NodeEvent` / `CnLink` /
  `NameEvent` / `RegisterError` / `CnEffect`, `Config.Error`, `Control.CtlRelease` /
  `CtlChunk`, `GlobalPid.Pid`, `GlobalRegistry.Entry`, `Handshake.HelloCert` / `Hello`,
  `Json.JsonValue`, `Merkle.MerkleTree`, `NodeCert.Revocation` / `SignedRevocation`,
  `NodeQueue.EnqueueError`, `NodeSend.Delivery`, `PeerRegistry.Peer`,
  `RemoteCall.CallRequest`, `SwimDriver.WireMsg` / `Event`, `Trace.Limit`. A derive needs
  every field type to be `Eq` too; `march --check stdlib/<any>.march` (which reports the
  whole stdlib) shows no `missing_impl`.
- **Not derived:** `GlobalRegistry.Names` (wraps a `Map`, which has no `Eq`; the test uses
  `Option.is_none`) and `LinearMap` (linear, holds its comparison function; the test matches
  on `dispose`'s result).
- **Internals allowed for now:** `test/test_stdlib_march.ml` ignores `stdlib_internal` in
  stdlib test files (`test_node`, `test_node_queue`, `test_peer_registry`). `march --check`
  still reports them. Open: `specs/todos/2026-12-14-stdlib-tests-call-internals.md`.
- **Test fixes:** `test_config` (its own `Limit` type clashed with `Dataframe.Plan.Limit`:
  renamed `ConnLimit`, derives `Eq`), `test_node_rpc` (qualified `RemoteCall.NoConnection`),
  `test_ring_buf` (`push_all` recurses instead of `List.fold_left`, whose accumulator is not
  linear), `test_cluster_node` and `test_control` (capability declarations the CLI wanted).
- The known-failures list is empty, so it and its reader are deleted.

Found on the way: a `derive Eq` in a stdlib module whose field type has no `Eq` is not
reported when a program merely uses the module (the stdlib's own diagnostics are hidden),
and at run time the interpreter's derived `==` then returned `false` for equal values
(`CapEntry` before `Arg` derived `Eq`). Filed as
`specs/progress/2026-12-14-stdlib-derive-eq-missing-field-impl-silent.md`.
