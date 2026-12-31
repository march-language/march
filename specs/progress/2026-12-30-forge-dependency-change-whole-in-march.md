# `forge deps` and `forge add` finish in March

2026-12-30. Follows `2026-12-30-forge-add-in-march.md` and
`2026-12-30-forge-facts-collected-in-march.md`.

The March program used to stop at the verdict on the new packages and write it to a
file; forge read it, showed or recorded the calls (which takes the compiler's facts,
collected in OCaml then) and put the old files back. The program collects the facts
itself now, so it finishes: `forge/march/dep_change.march` (`ForgeDepChange`). The
verdict file and its seven words are gone, and `forge/lib/dep_change.ml` went from 94
lines to 33.

A toolchain without `march caps --declared` used to be found out after the install.
The program asks before it changes anything now and leaves such a project to the
OCaml code.

`forge audit --paths` and the calls that `forge audit --record` keeps are in the
program too. `forge audit --record` said each unknown key in a manifest twice; it says
it once.

Test: `forge/test/test_forge_march.ml` (`forge deps`, `forge add`),
`forge/test/test_audit_paths.ml`, `forge/test/test_audit_march.ml`.
