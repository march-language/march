# `--check-json` never prints `no_alloc` contract diagnostics

Found 2026-11-10 (ocap phase 3). `bin/main.ml`'s `--check-json` arm prints the front end's
diagnostics and exits 0 before `contract_diags` (the lowered-TIR `no_alloc` / `cap portable`
verdicts that `--check` prints) is ever forced. So `forge fix`, which reads `--check-json`,
never sees them, and a program `--check` rejects on a contract looks clean to it. Phase 3 adds the
TIR capability diagnostics to `--check-json`; the contract ones should follow the same path.


## Fixed (2026-12-14)

The `--check-json` arm in `bin/main.ml` printed the front end's and the capability checks'
diagnostics and exited before `contract_diags` was defined. It now runs after
`contract_diags` and adds them (when the front end is clean, as `--check` and `--emit-core-ast`
do). The golden `test/errors/no_alloc_1.json.expected` was empty and now holds the `no_alloc`
diagnostic (regenerated with `UPDATE_ERRORS=1`). No other case of the 522 changed.
