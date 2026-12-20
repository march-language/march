`[P2]` `march check FILES` runs no refinement checks, so a library `forge build` misses them (2026-12-16)

Found while planning `2026-12-04-check-json-multi-file-vs-march-check.md`. `run_check_cmd`
(`bin/main.ml:8042`) typechecks the combined program and, when that is clean, runs the contract
and capability checks. It never runs `Refine_check`, `Division_safety`, `Overflow_safety`,
`Panic_surface_by_proof`, `Cap_infer` or `Precond_infer`, which `compile` runs for `--check` and
`--check-json` (`bin/main.ml:4736-4843`).

Run on e591fe34f, with `test/errors/division_by_zero_1.march` copied in as a library file beside
a second library file:

```
march check lib/lib2.march lib/div.march    -> no output, exit 0
march --check-json (same files)             -> division_by_zero error
```

`forge build` on a library and `forge check` use `march check` (`Cmd_build.check_all`,
`forge/lib/cmd_build.ml:975`), so a library with a refinement error builds clean and fails only
in a consumer's build.

## Fix

Factor the refinement sequence into one function shared by `compile`, `run_test_cmd` (which has
a third copy, `bin/main.ml:3392-3442`) and the combined check. This is PR 4 of section 9 in
specs/plans/2026-12-16-large-unblocked-bugs-plan.md. It changes `forge build` verdicts for
libraries, so it needs a changelog entry, and it adds solver time to every library build.
Unverified: whether the refinement passes need the pre-desugar declarations of every listed
file (`compile` passes the entry's only).

## Fixed (2026-12-20)

Reproduced as the todo says (`march check lib2.march div.march` exit 0, no output).

`bin/main.ml` has one refinement sequence now, `run_refine_passes`: `Refine_check`,
`Division_safety` + `Overflow_safety`, `Panic_surface_by_proof`, `Cap_infer`,
`Precond_infer.attach_promoted_fixes`, `report_z3`, solver shutdown, with the
termination/infer flags and the HCR baseline set up first. Three hooks
(`after_refine`, `after_safety`, `after_panic`) run each caller's report printers at the
points they always ran, so `compile` and `run_test_cmd` keep their exact order (the
suggestion probes stay after the panic surface). Both now call it, and so does
`run_check_cmd`, once the combined program typechecks and not under `march caps`: on the
same `LibCheck` program the contract checks lower, with every listed file's pre-desugar
module for the audit, the listed and imported files as user files, and the stdlib-body
skip `compile` uses. Its errors and warnings print and fail the check like the
typechecker's. `march check` also sets `proof_based_panic_surface` now (not `march
caps`), so a `cap no_panic` call guarded by a proof is admitted there as under `--check`;
the caveat in `specs/lang/capabilities.md` saying otherwise is updated.

Cost: about 2.5 s of refinement on a small two-file library on a loaded machine (the
same passes `--check` runs on one file).

Tests (`run_compiler`, `cap_package`, Slow): a two-file library with an unguarded
division in `cap no_panic` fails `march check` with `[division_by_zero]`; its twin with
the guard passes; both also guard a `List.tail`, which only the proof admits.
Not done here: plan steps 3 and 5 of section 9 (one combined-program builder, multi-file
`--check-json` through the combined check), which have their own todos.
