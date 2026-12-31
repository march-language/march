# `forge refine` runs in March

2026-12-30. Phase 4d of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/cmd_refine.march` (`ForgeCmdRefine`) ports `forge refine FN`, `--all`,
`--postconditions`, `--apply`, `--infer` and `--fixpoint`. The compiler already did the
inference. It also writes a proposal into the source now:

    march refine-edit FILE LINE FN (--return ANNOTATION | (--param NAME ANNOTATION)...)

That is `lib/refactor/refine_apply.ml`, which the OCaml fallback calls too. It checks
that the edited file still parses before it writes.

Removed from the OCaml code: the loop of rounds for `--fixpoint --apply`. Nothing
reached it since `--fixpoint` became another name for `--infer`.

Test: `forge/test/test_forge_march.ml`, "forge refine asks, reports and edits the same
from both".
