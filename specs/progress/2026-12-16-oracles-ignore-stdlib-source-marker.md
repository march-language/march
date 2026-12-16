# Oracles ignore the `-- compile-flags: --stdlib-source` marker (2026-11-13)

Ocap phase 2b, Task 15 follow-up. Since Task 9 about 20 cluster-plumbing fixtures under
`test/native` (`node_*_loopback`, `monitor_*`, `rpc_auto_enroll`, `close_returns_ok_atom`,
`file_handle_leak_probe`, bench `cluster_frames`, ...) carry the header
`-- compile-flags: --stdlib-source`. `test/test_ir_verify.ml` (`header_compile_flags`),
`scripts/two-node.sh` and `specs/lang/golden/sanitize.sh` read it; `scripts/ir-oracle.sh`,
`scripts/refine-oracle.sh` and `scripts/types-oracle.sh` do not. So the IR oracle skips
those fixtures and refine/types record only `stdlib_internal` errors for them: a change to
the cluster plumbing's IR or refinement results is invisible to all three oracles.

Fix: have each oracle read the marker from the first 5 lines and pass the flag, as
`header_compile_flags` does; prove it RED by perturbing one plumbing module.

## Fixed (2026-12-16)

Each of `scripts/ir-oracle.sh`, `scripts/refine-oracle.sh` and `scripts/types-oracle.sh` has a
`header_flags` helper: it reads the first five lines of the fixture for
`-- compile-flags: --stdlib-source` (same rule as `header_compile_flags` in
`test/test_ir_verify.ml`) and the worker passes the flag. In the types oracle the flag goes
before `--emit-core-ast`, which takes the file as its own argument.

`bench/cluster_frames.march` and `bench/node_send_frames.march` need the flag too but carried
no header (the bench gate passes it by name), so the IR oracle skipped them; both now have the
header line.

What was run (Linux container, no z3 installed):

- **IR oracle, full corpus (602 fixtures).** Baseline with the patched script: all 23 marked
  `test/native` fixtures are hashed (they were `SKIP`). Then a string literal in
  `test/native/block_sender_loopback.march` was changed and `check` run: `IR CHANGED`, exit 1,
  with that fixture's hash moved and the two bench fixtures going from `SKIP` to a hash. The
  8 remaining skips are not `stdlib_internal` (parse errors in `bench/http_get*`, JS-only
  fixtures, two `unknown_qualified_name`, one `cap_result_unhandled`).
- **Refine and types oracles, one fixture, not the full sweep.** The worker functions were
  extracted from the old and the new scripts and run on `block_sender_loopback`. Old: 31
  `[stdlib_internal]` errors, `--emit-core-ast` verdict `reject`. New: no such error, verdict
  `accept`, the refinement summary line is recorded. After perturbing the fixture (a `String`
  helper made to return an `Int`) the new workers' output changed in both oracles (new
  `type_mismatch` lines, a different core-AST hash). An unmarked fixture (`tuple_eq`) gives
  byte-identical output from the old and new workers.

Not run: the full refine and types sweeps (no z3 on the machine, so refinement results there
are all `solver_unavailable`). Any cached `scripts/oracle-base.sh` baseline is invalidated by
the script edit, as designed.
