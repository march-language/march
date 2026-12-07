`[P1]` z3 never finished the model of a `sat` query with a Float field in a datatype (2026-12-06)

Found on vigil with 0.9.0: `forge fix` took about 14 minutes, nearly all of it waiting on z3, and
`forge test` printed `solver_unavailable` ("z3 ... stopped responding; 4 of 428 queries got no
answer") for a test file. `march --check lib/vigil_float.march` alone took 184 s.

**Cause.** z3 4.16.0 loops without end building a model when it needs a value of a datatype with a
`Float64` field distinct from the ones it has: `datatype_factory::get_fresh_value` asks the
floating-point value factory for a fresh value and never gets one (sampled with `sample`; minimal
query: a list of `(Float64, Bool)` tuples under `distinct`). March hit it for any record or tuple
with a `Float` field (vigil's `Params`, a `List((Float, Bool))`). The rlimit does not bound model
construction, and neither does z3's `-t`. Two forms:

- incremental (`check-sat-assuming`, stage-2 reflection): `sat` is printed, then `(get-model)`
  never returns;
- plain `check-sat`: z3 builds the model before printing `sat`, so even the verdict never comes.

Each such query cost the 60 s hang backstop, was left unanswered and uncached (so every file that
loads the library paid it again), and three in a row disabled z3 for the rest of the run.

**Done.** `Solver.check` (`lib/refine/solver.ml`) treats a query that declares a datatype with a
`Float64` field as hazardous:

- it is first asked with `(set-option :model false)`, which always answers; `unsat` and `unknown`
  are final;
- a `sat` is asked again with models on under a 1 s wait (`MARCH_Z3_MODEL_BACKSTOP_MS`); if the
  model does not come, `Solver.Model_hung` is raised and `Refine.try_check` reaps that z3 and
  returns `Sat []`: refuted, without counterexample values, cached like any verdict, and not a
  solver failure.

Every query now writes `:model true` or `:model false` explicitly, because z3's `(reset)` does not
restore that option (a later query on the same process would silently lose its model).

vigil: `march --check lib/vigil_float.march` cold 184 s → 13 s (4 queries × 1–2 s), warm 3 s, no
`solver_unavailable`; the verdict tallies are unchanged (252 unsat, 176 sat).

Tests (`test/test_refine.ml`, group `rlimit`): `a_model_that_never_comes_keeps_its_verdict` (fake
z3) and `float_datatype_model_does_not_hang` (the real one, on the minimal query).
