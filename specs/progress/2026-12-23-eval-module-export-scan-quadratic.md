# Loading a module in the interpreter scans every inherited binding against every own name

**Filed:** 2026-12-23, from the A2 profile (`specs/progress/2026-12-23-refine-second-pass-reuse.md`).

`Eval.eval_decl`'s `DMod` arm exports a module's bindings with `is_own_key`
(`lib/eval/eval.ml`, "Also export keys like \"B.f\""): for every binding of the module
environment, which still holds every binding inherited from the enclosing scope, it runs
`List.exists` over the module's own names and allocates `String.sub` and `n ^ "."` per test.
On forgepm (about 21 000 decls) `Eval.eval_module_env` takes about 0.5 s, most of it there.

Who pays: `march run` and `march test` at start-up, and the refinement checker's witness
harness (`Witness.module_env`), which evaluates the whole program once per check to confirm a
counterexample by running it.

To fix: put the own names in a `Hashtbl` and test `k` and its prefix before each `.`; no
allocation. Guard: `scripts/run-tests.sh eval stdlib_march`, `bench/run_interp_bench.sh
--modes interp` (the ir oracle does not see `lib/eval/`).

## Fixed (2026-12-23, same PR as the refinement change)

It turned out to block that PR: #1639 (lemmas across the stdlib) added declarations to the
stdlib, the scan grew with them, and CI's "Check stdlib `march>` doctests" step, which starts
one REPL session per module, went over its 15-minute limit on `main` and on every branch that
merged it. Stack samples of a warm `march repl` start put 11 of 12 interpreter samples in
`is_own_key`.

`is_own_key` now looks `k` up in a `Hashtbl` of the module's own names, and then each prefix
of `k` that ends before a `.`. Same answer for every key: an own name, or an own name, a dot
and at least one more character.

Measured on a warm `march repl` session that evaluates `1 + 1` (4-core Linux): `eval_decls`
1.2 s to 0.16 s, the whole session 1.75 s to 0.93 s.
