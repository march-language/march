# Allocation facts are computed only when something reads them (2026-12-03)

Phase 0, item 3 of `specs/plans/incremental-compiler-plan.md`.

## Symptom

At the end of every `Contract_pipeline.run` (every compile, every check that
lowers), `Alloc_contract.allocating_fns` and `retaining_fns` walked the final
TIR. Their only readers are `Alloc_contract.check`, which looks them up only
for a declared obligation (`Hard`/`Warn` for `allocating`, `Transient` for
`retaining`) or a function carrying a NoAlloc policy (`has_noalloc_policy`),
and `--report-contracts` / the LSP's contract lens (`generation_candidates`).
On a program with neither, 0.5-0.6 s per compile on `examples/topology_app`
and forgepm, 0.2 s on `test/stdlib/test_dataframe.march` (the `opt` ->
`alloc-contract` stamps of `--timings`), spent for nothing.

## Fix

`Contract_pipeline.result.allocating` / `.retaining` are now `Lazy.t`.
`Alloc_contract.check` takes them lazily and forces `allocating` only on
reaching a policy-carrying function or an obligation declaration of the
matching form, `retaining` only for a `Transient` one; the decl lookup now
comes first, the verdict lookup second (same results: a decl with no verdict
was and is skipped without being marked seen). `--report-contracts` and the
LSP force both, as they read both. `Kind.rebind` and the `k_table` handed to
the emitter are unchanged.

## Result

`--timings`, `test/stdlib/test_dataframe.march` compiled cold (fresh HOME and
cwd, interleaved): `opt` -> `alloc-contract` 1.07-1.11 s before, 0.20-0.21 s
after. (That run's absolute stamps came from a different stdlib copy, see the
note in `specs/plans/incremental-codegen-cas-baseline-4.md` §18; the step
itself does not depend on it.)

## Tests

`scripts/ir-oracle.sh`: zero diff against main, after going red on a
deliberate perturbation. The alloc-contract suites (`test_alloc_contract.ml`,
the `no_alloc` cases in `test_compiler.ml`) pass: a program with an
obligation gets the same verdicts.
