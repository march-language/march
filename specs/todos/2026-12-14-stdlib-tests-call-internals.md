`[P3]` Stdlib test files call `@[stdlib_internal]` functions (2026-12-14)

`test_node`, `test_node_queue` and `test_peer_registry` call `NodeQueue.start`,
`PeerRegistry.make`, `PeerRegistry.no_fd`, `PeerRegistry.add_data` and others to test them
directly. `march --check` rejects each call (`stdlib_internal`). The owner chose to allow it
for now: `test/test_stdlib_march.ml` ignores that one code in stdlib test files.

Open: a real way for a stdlib test to say it may name internals (an attribute on the test
module, or a path rule in the type checker's `span_may_name_internal`), so `march test` on
these files works too. Then remove the exception in `run_stdlib_test`.
