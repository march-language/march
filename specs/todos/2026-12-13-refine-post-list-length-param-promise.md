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
