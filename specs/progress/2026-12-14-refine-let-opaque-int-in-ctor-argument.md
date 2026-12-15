`[P3]` A constructor passed as a call argument fails to reflect when one of its fields mentions an unreflected `Int`.

Found proving `Set`'s insert (2026-11-08). In

```march
let bm = bitmap_set(0, s1)
wrap_slots(SBranch(bm, Cons(n1, Cons(n2, Nil))), acc)
```

`wrap_slots`'s contract `sentry_elts(_) == sentry_elts(nd)` is relational in
`nd`, so the argument `SBranch(bm, ..)` must reflect, and a field that is a
`let` of an unreflected call (or the call itself, `SBranch(bitmap_set(0, s1),
..)`, or `s1 + s2` over such lets) makes the whole argument fail: the postcondition
is solver-undecided. The same field as a parameter proves, and the same
constructor as a direct return tail proves (an `Int` payload the reflection
cannot place is an unconstrained `Int` there). `stdlib/set.march` works around
it with `wrap_pair`, which takes the bitmap as a parameter.

Fix: when reflecting a call argument at a datatype sort, give an `Int` field
that does not reflect a fresh unconstrained constant, as `reflect_at` does for
a tail (`Refine_post`, the `Smt.SInt` arm). Done when the inline form above
proves and `wrap_pair` can go.


## Fixed (2026-12-14)

Cause: the induction (Tier 2) path inlines `let` bindings, so in `Set`'s
`branch_nodes` the field `bm` became `bitmap_set(bitmap_set(0, s1), s2)`, a
call with no contract. `reflect_dt`'s arm for another function's call
instantiates that function's proved contract at the call's arguments and
translates it with `pred_term_as`; the translator met the call inside
`SBranch(…)`, failed, and the conjunct was dropped silently. The goal then
had nothing linking the result to `n1`/`n2`.

Fix (`lib/refinecheck/refine_post.ml`, `check_post_induction`'s `reflect_dt`):
translate the contract as before; only if a conjunct fails, retry with each
constructor argument (whose datatype Tier 2 declares, via `sort_of_ctor`)
bound to a fresh `$t2carg<N>` constant equal to its `reflect_dt` term.
`reflect_at` already makes an untranslatable `Int` field an unconstrained
constant (as for a tail), so the conjunct now reads a measure of a NAME and
translates. A conjunct that translated the first time keeps that term. The
self-call branch has always done the same for its arguments.

`stdlib/set.march`: `wrap_pair` removed; `branch_nodes` calls `wrap_slots`
directly. Every `Set` obligation still proves (30 proved, 0 skipped through a
`Set.insert` caller). Dropping `n2` from the inlined call leaves
`branch_nodes` unproved.

Test: `test/test_refine_stdlib_sweep.ml` `ctor_args` (group
`reflect-stdlib-sweep`): a user `Node(a)` copy of the shape; `pair` proves,
`pair_bad` (drops `n2`) does not. Before the fix `pair` was
solver-undecided.
