# `[P4]` Stale JS runtime copies under `test/native/` and `test/whole_program/` (2026-12-19)

`test/native/march_runtime.mjs` and `test/whole_program/march_runtime.mjs` are identical
(blob `9ec71ce4b`), 369 lines, while `runtime/march_runtime.mjs` is 1,966.

History (GitHub API; the local clone is shallow, so `git log` there blames the boundary
commit `7e07e9e4e`, a `github-actions[bot]` docs commit, which only looks like it added
them): both were added on purpose in `5d052e454` (2026-06-21, "feat(ffi): env-routed error
protocol") as JS runtime shims, kept in sync by hand for a few commits, last changed in
`3be28994b` (2026-09-09). Since then every runtime change has skipped them.

Nothing uses them: no `test/dune` rule, script, workflow or OCaml test names either path.
The JS tests copy `runtime/march_runtime.mjs` into `_build/default/test/` (`test/dune`,
"Copy march_runtime.mjs once") and compile with `--no-copy-runtime`. The only mentions are in
`specs/plans/2026-07-27-string-performance-phase2.md`, a historical plan.

## Fix

`git rm` both files after one check that no local workflow (running `node` on a
`test/native/*.mjs` by hand) still expects a runtime there. If something does, have it copy
`runtime/march_runtime.mjs` instead of keeping a copy in the tree.
