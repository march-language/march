`[P2]` A list parameter's length promise does not reach the function's own return refinement.

Left over from `specs/progress/2026-11-08-list-length-recursion-gap.md` (2026-12-13), which
fixed the call-site half.

```march
fn tail_len(n : Int, xs : {List(Int) | len(_) == n}) : {Int | _ == n} do
  match xs do
  Nil -> 0
  Cons(_, xt) -> 1 + tail_len(n - 1, xt)
  end
end
```

The recursive call's precondition proves. The return `_ == n` is `solver-undecided`
(`march --check --refine-report-sites=all`). In the `Nil` arm the path gives `len(xs) == 0`
and the goal is `0 == n`; the link is the parameter's promise `len(xs) == n`, which the
postcondition check never asserts: `Refine_post.scope_facts` loads only the SET measures of
a measure-only entry and drops a predicate that mentions `len` ("carrying `len` through a
postcondition is still separate work"). The `Cons` arm also needs the recursive call's
proved return (`tail_len(n - 1, xt) == n - 1`).

Do: load a measure-only entry's `len` facts in `scope_facts` over the symbol the path
resolvers of `check_post` use for `len(name)`, and check the definite-failure rule there
still sees a complete scope (the `complete` flag). Then `zip_vec(n, xs : Vec(Int, n), ys :
Vec(Int, n)) : Vec((Int, Int), n)` from the original todo.

Related, once that works: `List.map` (`len(_) == len(xs)`) and `List.zip` /
`List.zip_with` (`len(_) == min(len(xs), len(ys))`) have no length contracts, so a list
built by them cannot carry `Vec(_, n)` from the stdlib.

Done when `tail_len` above has no undecided obligation, and a variant returning `n + 1`
is rejected.

## Fixed 2026-12-13

Two facts were missing from the return check's query, and both are needed.

1. `Refine_post.scope_facts` now loads a list parameter's length predicate: `len(_)` becomes
   the Int constant `len$xs` (the symbol `check_post` builds for `len(xs)`), with
   `len$xs >= 0`. Sibling names in the predicate (`n`) are declared as a scalar entry's free
   names are. A predicate that mixes a set measure with a free name still drops whole.
2. `Refine_scope.list_pattern_len_fact`: a `Nil ->` arm of `match xs` puts `len(xs) == 0` on
   the tail's path, `Cons(_, t) ->` puts `len(xs) == len(t) + 1`, any other `Cons` arm
   `len(xs) > 0`. Before, only the `elts` fact was there, so `Nil -> 0` had nothing to
   compare `n` with. Not emitted when the program declares its own `len` measure. Tier 2's
   `check_tail` skips the fact (its pattern equation already says it).

Side effects, all toward the truth: `fn count(xs) : {Int | _ == len(xs)}` (hand-written
length) now proves; an unreachable `Nil` arm under `len(_) > 0` is no longer reported as a
violation; a wrong `Nil` arm under `len(_) >= n` is now a violation instead of undecided
(the scope is complete, so the model is a real input).

Not done: `Cons(_, Nil) -> 1` against `_ == n` (a nested pattern gives only `len(xs) > 0`),
and length contracts for `List.map` / `List.zip` (the "Related" paragraph above; see
`specs/todos/2026-12-13-list-map-zip-length-contracts.md`).

Tests: group `gap-list-length-post` (12 cases: 4 proofs, 4 rejects, 4 controls).
