# Refinement reflection: a `let`-bound tuple or record literal, then passed

Closes the third bullet of `specs/todos/2026-10-31-reflection-encoder-gaps.md`
(the todo stays open for its other two bullets).

`let q = (x, 0)` then `need(x, q)` against `q : {(Int, Int) | _ == (x, 0)}`
was `unconstrained-subject`, and a record (`let p = { px: x, py: 2 }` then
`needp(x, p)` against `{Pt | _.px == x}`) was `unreflectable-subject`, while
the direct spellings `need(x, (x, 0))` and `needp(x, { px: x, py: 2 })`
proved. The laundering channel (`lets` in `Refine_check.visit`) recorded only
applications, lambdas and aliases, and a call never substituted an entry for
a bare-name argument.

Fix:
- `lib/refinecheck/refine_check.ml`: a `let n = <tuple or record literal>`
  is recorded in `lets`, unless the literal reads `n` itself (the rule an
  application entry already follows). `launder_shadow` retires the entry
  when `n` or a name the literal reads is rebound.
- `lib/refinecheck/refine_call.ml`, `check_call_stage`: an argument that is
  a bare name with such an entry is checked as the literal.

Diagnostics keep the parameter's own name ("argument `q` of `need`").

Test: `test/test_refine_stdlib_sweep.ml` `let_literals` (group
`reflect-stdlib-sweep`): the tuple and the record prove, `let q = (x + 1, 0)`
is reported violated, and `let q = (x, 0); let x = x + 1; need(x, q)` is not
proved (the rebinding retires the entry).
