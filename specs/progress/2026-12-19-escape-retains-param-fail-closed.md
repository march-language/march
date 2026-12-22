# `[P4]` Escape: `retains_param` should fail closed on an argument index past the callee's arity (2026-12-19)

Filed by the review of PR #1582. This predates that PR; the PR did not introduce it.

`lib/tir/escape.ml` `may_retain_table`'s `retains_param` treats an argument index past the
callee's parameter count as not retaining (`i < Array.length a && a.(i)`). The clearing side,
`callee_cannot_retain`, is conservative for the same case.

TIR `EApp` appears to always be saturated, so the review could not reach this. But since
2026-12-19 this table is the only thing between a stack cell and a store, so it should fail
closed: `| Some a -> i >= Array.length a || a.(i)`.

Done when that change lands and `scripts/oracle-base.sh ir` shows no IR change (or explains each
change).

## Fixed (2026-12-22)

`retains_param` treats an index past the callee's parameters as retaining. Test:
`test/test_eval.ml`, "argument past the callee's arity blocks promotion", on hand-built TIR
(a reading callee called with one argument too many), since no source program reaches it.
