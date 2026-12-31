# The version solver in March

2026-12-30. Round 3b of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/solver.march` (`ForgeSolver`) ports `Resolver_pubgrub.solve` and the
in-memory index of `Resolver_registry`. `forge deps`
(round 3c) uses it.

## What is not ported

- **Incompatibilities.** The OCaml solver records them, but no answer depends
  on them: a recorded one always names the version just chosen, so the check
  that would report a conflict from it never succeeds, and the text it would
  print (`render_conflict`) is never reached. `CircularDep` is never made.
- **The index file** (`load_from_file`, `save_to_file`). Only tests call them.

Neither solver goes back to an older version when a requirement rules out one
already chosen, in spite of the name PubGrub. `test_regression.ml` documents
that. The port keeps it.

## The order of `forge.lock`

The OCaml solver gave its answer in the order of a hash table, and `forge deps`
wrote the registry packages to `forge.lock` in that order. Both solvers now
sort by name, so a project with several registry packages can see its entries
change places once.

## Test

`forge/test/test_forge_march.ml`, "the version solver chooses and explains the same
from both": 4,000 graphs from a fixed seed, the versions chosen or the whole
explanation.
