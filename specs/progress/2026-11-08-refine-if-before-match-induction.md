`[P2]` Induction fails when an Int guard comes before the `match` on the list

Found 2026-11-08 while proving HAMT measures (`specs/progress/2026-11-08-nested-set-measures.md`).

This is solver-undecided:

```march
pfn lins(lst : List(a), idx : Int, e : a) : {List(a) | lelts(_) == union(lelts(lst), singleton(e))} do
  if idx <= 0 do Cons(e, lst)
  else match lst do
    Nil -> Cons(e, Nil)
    Cons(h, t) -> Cons(h, lins(t, idx - 1, e))
    end end
end
```

The same function with the `match` outermost and the `if` inside the `Cons` arm proves (group
`nested-measure`'s `ins_at`). Every base step proves on its own. So the gap is in how the
recursive call's hypothesis, or the `Cons` arm's facts about `lst`, are carried when the `match`
sits under an `if`. The stdlib's HAMT insertion helpers are written in the failing shape. Either
fix this, or stage B of `2026-11-06-prove-map-set-contracts.md` rewrites them match-first.

Done when the program above proves, and a REJECT variant (drop `singleton(e)`) does not.

## Fixed 2026-12-13

Cause: the postcondition checker does induction only on "Shape 2", a clause whose WHOLE body is
a `match` on a parameter. With the `if` first, the body went to the induction-free tail walk
(Shape 3), which asserts no pattern equation. The `Cons(h, t)` arm's query then had the
induction hypothesis about `t` but no `lst = Cons(h, t)`, so nothing tied `ces(lst)` to it.

Fix (`lib/refinecheck/refine_post.ml`): Shape 2's engine is now a function (`shape2`) over the
leaves of the body's leading `if` tree (`if_leaves`, `induction_if_match`). A leaf that matches
on the parameter is checked arm by arm with its pattern equation, as before; the `if`
conditions join each tail's path. Any other leaf (the branch that returns without looking at
the parameter) is checked as a catch-all arm is: no pattern equation. Still one obligation per
function. All `match` leaves must be on the same parameter, else the body stays Shape 3.
`post_induction_checks` accepts the new shape too.

Tests: group `nested-measure`, `ins_if` (proved) and four REJECT variants (contract drops
`ne(e)`, wrong `if` branch, wrong `Nil` arm, `Cons` arm drops the head).
