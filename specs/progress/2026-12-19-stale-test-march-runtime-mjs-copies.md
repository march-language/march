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

## Fixed (2026-12-22)

Both copies are gone. Their only readers were 13 tracked `.mjs` files beside them
(`test/native/{actor_counter,atom_ctor_field,...}.mjs`, `test/whole_program/zoo.mjs`):
compiler output from the same period, each next to its `.march` source, which no rule,
script or test names (the dune rules compile `js_<name>.mjs` fresh into `_build`). Two of
the four tried no longer ran. They are removed too; `march --target js -o x.mjs FILE`
makes a current one, with the runtime beside it. The hand-written helpers
(`js_*_helper.mjs`, `js_byte_view_cache.mjs`, `js_bundle_mods/`, `js_amb_mods/`,
`js_dom_unlisten.mjs`) stay.

Checked: the rules whose helper modules import the runtime (`js_bundle`,
`js_binary_string`, `js_byte_view_cache`) build and match their goldens without the copies.
