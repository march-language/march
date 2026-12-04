# The check lowers the program once, not twice (2026-12-03)

Phase 0, item 2 of `specs/plans/incremental-compiler-plan.md`.

## Symptom

When both ran, `march check` / `march --check`'s two TIR-side passes each
lowered the whole program and ran `Contract_pipeline.run` on it:
`Contract_pipeline.check_contracts` (the whole pipeline) and
`Cap_static.check_program` (the lowered module for host scopes, then the
pipeline up to the pre-opt snapshot, stopped by raising from `before_opt`).

## Fix

`Contract_pipeline.shared_check ?type_map ~opt ~full m` builds one lazy
lowering and one lazy pipeline run that captures the pre-opt snapshot through
`before_opt` without raising, and raises (stops) there only when `full` is
false. Both passes take it as `?shared`: `check_contracts` reads the final
result, `check_program` the lowered module and the snapshot. Each failure is
kept as `Error exn` and re-raised inside the consuming pass's own handler, so
`no_alloc_unchecked` / `cap_unchecked` read exactly as before; a failure after
the snapshot is the contract pass's alone, as it was.

`full` is the contract pass's gate (`check_contracts_needed`, now exposed) and,
in the compile driver, "this mode forces the contract pass" (`--check-json`
forces only the capability pass), so a mode that never reads the final result
never runs past the snapshot.

## Do the two lowerings agree? (reconciliation)

- Type map, `opt`, the program value: the same at both call sites (`march check`
  now builds one `whole` program value for both, instead of two equal ones).
- `test_mode`: the contract pass always lowers with it off; the capability pass
  with `!do_test`. Shared only when `--test` is off.
- `is_js`: the contract pass always runs the native pipeline; the capability
  pass the target's. Shared only for native targets.
- `decls`: the contract pass hands `run` the program's allocation
  declarations, which root their functions against `dce-pre-mono` and
  `dce-early`, both before the snapshot; the capability pass hands none.
  `shared_check` returns `None` when any declaration is an obligation
  (`Hard`/`Warn`/`Transient`, the only forms that root), so up to the snapshot
  the two `run`s are identical.

In every unshared case each pass lowers for itself, as before.

## Result

`march check` of depot 0.4.0's `lib/` (main, warm, interleaved, 3 runs):
9.1-9.2 s before, 7.3 s after (one run 9.6 s), identical output.

## Tests

`scripts/check-diag-oracle.sh` (new in item 1's PR, or here if this lands
first) records `march check` / `march --check` stderr and exit status over the
repo's forge projects, `test/imports/`, the `test/errors` corpus and depot
0.4.0's `lib/`: identical before and after. The capability-ceiling, host-scope,
net-scope, mode-parity, alloc-contract and portable suites pass.
