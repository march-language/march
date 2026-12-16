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
