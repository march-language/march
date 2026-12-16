`[P3]` Stdlib test files call `@[stdlib_internal]` functions (2026-12-14)

`test_node`, `test_node_queue` and `test_peer_registry` call `NodeQueue.start`,
`PeerRegistry.make`, `PeerRegistry.no_fd`, `PeerRegistry.add_data` and others to test them
directly. `march --check` rejects each call (`stdlib_internal`). The owner chose to allow it
for now: `test/test_stdlib_march.ml` ignores that one code in stdlib test files.

Open: a real way for a stdlib test to say it may name internals (an attribute on the test
module, or a path rule in the type checker's `span_may_name_internal`), so `march test` on
these files works too. Then remove the exception in `run_stdlib_test`.

## Fixed 2026-12-15: a path rule in the type checker

`Typecheck_builtins.file_is_stdlib_test` (`lib/typecheck/typecheck_builtins.ml`): a file under
`test/stdlib/` beside a registered stdlib root may name `@[stdlib_internal]` functions and
stdlib-only builtins; `span_may_name_internal` now includes it. For a dune-staged stdlib
(`<repo>/_build/default/stdlib`) the rule uses the source tree's `test/stdlib/`. Nothing else
is relaxed: a `test/stdlib/` anywhere else is user code, and an installed compiler's stdlib has
no such sibling.

- `march --check` and `march test` now accept `test_node`, `test_node_queue` and
  `test_peer_registry` (a copy of `test_node.march` outside the repo is still rejected, 4 errors).
- `run_stdlib_test` (`test/test_stdlib_march.ml`) no longer ignores `stdlib_internal`; it
  registers the stdlib root as the driver does, so the type checker applies the rule.
- `test/test_stdlib_only.ml`: "stdlib test files may name internals" pins the rule (beside the
  root, the staged layout, and three negatives).
