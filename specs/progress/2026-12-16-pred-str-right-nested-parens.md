# `pred_str` keeps the parentheses of a right-nested operand: already fixed, now pinned

From `specs/todos/2026-10-27-termination-metric-gaps.md` ("`pred_str` drops the
parentheses of a right-nested subtraction": `grow(n - (0 - 1))`'s obligation printed as
`$c_n - 0 - 1`).

It no longer reproduces on main (`e591fe34`): `Refine_scope.pred_str_prec` renders a
binary operator's right operand one precedence level up, so the ledger row reads
`0 <= 100 - ($c_n - (0 - 1)) && 100 - ($c_n - (0 - 1)) < 100 - $c_n`.

Pinned 2026-12-16 in `test/test_refinecheck.ml` ("vocab: every mined text parses back
to its AST"): `_ - (0 - 1) > n`, `_ - 0 - 1 > n` and `n - (_ + 1) >= 0` must print back
exactly as written. The item is removed from the todo; the multi-head metric item stays
open there with what was found.
