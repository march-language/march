`[P3]` Refinement: a hand-written scalar accumulator recursion does not prove its return

Filed 2026-10-18 with phase 1 of `specs/2026-10-18-fold-accumulator-invariants-design.md`
(its row f19 and §7, "Hand-written accumulator recursion"). The fold rule covers a CALL to
a parametric fold; it says nothing about a function that is itself the loop:

```march
fn sum_nn(xs : List({Int | _ >= 0}), acc : {Int | _ >= 0}) : {Int | _ >= 0} do
  match xs do
    Nil -> acc
    Cons(h, t) -> sum_nn(t, acc + h)        -- postcondition: unreflectable-subject skip
  end
end
```

Measured on the phase 1 branch: the return is an `unreflectable-subject` skip; with
`let r = sum_nn(t, acc + h); r` it is `solver-undecided`. The `acc + h` precondition at the
recursive call proves. What is missing is a SCALAR self-call induction hypothesis on the
definition side: Tier 2's hypothesis (`post_induction_shape`, `lib/refinecheck/refine_post.ml`)
requires an ADT base, so a scalar return of a self-call is never assumed. Fix direction: for a
closed scalar return refinement, a structurally decreasing self-call's result may assume the
return refinement (the same induction Tier 2 runs for ADT returns), gated exactly like it
(structural argument, every precondition of the recursive call PROVED). It is the definition
-side counterpart of the fold rule and unrelated to callers. The stdlib's monomorphic
`go` loops (`List.sum_int`, `Enum.sum`, `Stats.sum`) are this shape (design §6).

2026-11-06, stdlib lemma sweep S2: still open. `List.length_onto` was meant to carry
`{Int | _ == len(lst) + acc}` and is `solver-undecided` for this reason, as is a plain
`fn cnt(lst) : {Int | _ == len(lst)}` with `1 + cnt(t)`. The stdlib works around it with a
`Unit` lemma (`len_length_onto`), which does get an induction hypothesis
(`specs/progress/2026-11-06-stdlib-lemma-sweep-s2.md`, ruling 1).


## Fixed (2026-12-14)

Re-checked first: the todo's own example (`sum_nn`, a scalar accumulator
with `{Int | _ >= 0}`) already proved, in both the tail-call and the
`let r = …; r` forms, through the termination-certified induction hypothesis
(`Refine_post.ih_at`) that landed after the todo was filed.

What was still open is the 2026-11-06 addendum: `cnt` and `length_onto`
over `len`. The solver query had the hypothesis (`cnt$ret1 = len$t`) but
nothing linking `len$t` to `len$lst`: a list `match` arm's pattern fact
(`Refine_scope.list_pattern_fact`) stated only `elts`.

Fix: `Refine_scope.list_pattern_len_fact` (landed on main 2026-12-13, from
another branch): a `Nil` arm states `len(xs) == 0` and a `Cons(_, t)` arm
`len(xs) == len(t) + 1`, unless the program declares its own `len` measure.
This branch first added the same fact to `list_pattern_fact`; on merging main
it took main's version, which also respects a user `len` measure, and keeps
the tests below as the coverage for this todo.

`List.length_onto` could now carry its `len` contract directly instead of
the `len_length_onto` lemma; left as is.

Test: `test/test_refine_stdlib_sweep.ml` `acc_recursion` (group
`reflect-stdlib-sweep`): `sum_nn`, `cnt` and `length_onto` prove; `bad`
(`2 + bad(t)`) is still reported violated, with the witness `bad([0])`.
