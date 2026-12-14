`[P2]` Refinement: a multi-parameter named function passed as a callback has its preconditions obliged nowhere

Found 2026-10-18 while checking the other routes of the named-callback fix (review of the
fold-accumulator invariants phase 1; `specs/progress/2026-10-18-fold-invariants-phase1.md`,
"Review follow-up"). The pass-site domain check (`pass_site_obligation`,
`lib/refinecheck/refine_check.ml`) covers a callable of exactly ONE parameter: passing
`dec(k : {Int | _ > 100})` where `a -> {Int | _ > 0}` is expected is a violation
(`ap(n, dec)`, `Option.map(o, dec)`), the contravariance stance. A callable of two or more
parameters gets no obligation at all (`List.length gsg.param_names <> 1 -> None`):

```march
mod K do
  cap verified
  fn dec2(a : {Int | _ > 100}, _x : Int) : {Int | _ > 0} do a - 50 end
  fn go(ys : List(Int)) : Int do List.fold_left(ys, 1, dec2) end   -- 0 obligations; accepted
  fn ap2(x : a, y : a, f : a -> a -> Int) : Int do f(x, y) end
  fn go2(n : Int) : Int do ap2(n, n, dec2) end                      -- 0 obligations; accepted
end
```

`dec2`'s precondition is never obliged, so its "proved" return `> 0` does not hold of the
value `go([5])` computes (-49). No false PROOF follows any more: the demand route
(`need_pos(List.fold_left(ys, 1, dec2))`) now checks the named step's preconditions itself
and is a skip. But a contract is silently unenforced under `cap verified`. Fix direction:
extend `pass_site_obligation` to an arrow chain of the callable's arity, one symbolic
argument per position (`{base | true}` over an unrefined or type-variable domain, the
declared domain when refined), and check every refined parameter against them; then run the
refine oracle and the stdlib sweep, since stdlib code passing a two-parameter named function
with refined parameters to a fold becomes obliged (expected violations or skips there are
real findings, not regressions).

Pinned as wrongly accepted by `specs/lang/refine/reject/a02_multi_param_callable_domain.march`, listed in
`specs/lang/refine/known-accepted.txt` (2026-11-11). The fix removes that line.

## Fixed 2026-12-13

`pass_site_obligation` (`lib/refinecheck/refine_check.ml`) now covers a callable of n
parameters passed where an arrow chain of at least n domains is expected. It returns one
symbolic argument per position (`$cb_x`, `$cb_x2`, …), each carrying the expected domain's
refinement or `true`, and `check_pass_sites` checks every refined parameter of the callable
against them with one `check_call` (so a parameter refined by an earlier one, `b : {Int | _ >
a}`, is read against the right argument). A position the callable neither types nor refines
(`_x` with no annotation, at a type-variable domain) gets a name with no fact instead of
blocking the whole obligation.

Covered: top-level functions, local `fn`s and `let`-bound lambdas. Because the pass site
now obliges them, a local of two parameters passed this way is no longer an "escape" and its
body assumes its parameter refinements, as a one-parameter local already did.

Not covered, on purpose: an INLINE lambda of two or more parameters. Its annotated
accumulator is an invariant checked by the fold rule (`annotated_acc_of`), which requires
that no pass site obliges the lambda; the first version of this fix broke
`Enum.fold(pos, 1, fn (a : {Int | _ > 0}, x : Int) -> a + x)` (reported violated) and the
`~inline_lambda` switch restores it.

Stdlib: no stdlib function passes a refined multi-parameter named function, so the stdlib
verdict totals did not move (210 proved, 158 trusted, 40 skipped on a one-file check).

Corpus: `a02_multi_param_callable_domain` left `known-accepted.txt` and became
`specs/lang/refine/reject/s08_multi_param_callable_domain.march`; `KNOWN_ACCEPTED_MAX` is 2.
The counterexample text names a later argument as "`dec2`'s argument 2 is `0`".

Tests: group `named-callback-preconds`, the nine "pass site" cases.

## Follow-up: type-variable positions assume what their sources give (2026-12-13)

The first version made every type-variable position `{base | true}`, so the conformance
fixture `specs/lang/types/accept/t388_refine_named_step_precondition_discharged.march` was
rejected in CI: `List.fold_left(ys, 1, keep)` (`keep(a : {Int | _ > 0}, _x) : {Int | _ > 0}`)
and `List.fold_left(pos, 1, g)` (`pos : List({Int | _ > 0})`, `g(_a, x : {Int | _ > 0})`).
`pass_site_dom_fact` (`lib/refinecheck/refine_check.ml`) now gives such a position:

- the agreed element refinement of its variable (`lambda_domain_facts`, as the fold rule
  and inline lambdas use it); else
- the callable's own closed refinement `P` there, when every callee argument typed exactly
  `t` meets `P` (a scratch check), the arrow chain ends in `t` only if the callable's proved
  return implies `P`, and `t` appears nowhere else among the callee's parameters.

The reject twins t386 and t387 stay rejected. Tests in `named-callback-preconds`: both
positive cases, the base `0` (violated), a step that does not keep `P` (violated), and a
variable also fed by a `List(b)` argument (violated).
