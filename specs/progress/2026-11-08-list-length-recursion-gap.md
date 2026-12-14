`[P2]` A length hypothesis on a list parameter does not meet the length fact of a `match` arm.

Found while writing the refinement-alias worked example (2026-11-08).

```march
fn need(m : Int, xs : {List(Int) | len(_) == m}) : Int do 0 end
fn tl(n : Int, xs : {List(Int) | len(_) == n}) : Int do
  match xs do
  Nil -> 0
  Cons(_, xt) -> need(n - 1, xt)          -- solver-undecided
  end
end
```

Inside `Cons(_, xt) ->` the checker has `len(xs) == len(xt) + 1` (list-length narrowing,
`refine_check.ml`) and the parameter's `len(xs) == n`; `len(xt) == n - 1` follows linearly, yet the
precondition is `solver-undecided`. The same blocks every recursive length-carrying function
(`fn zip_vec(n, xs : Vec(Int, n), ys : Vec(Int, n)) : Vec((Int, Int), n)`, `tail_len`), while a
non-recursive `Vec(Int, n + 1)` result proves. Find which fact is missing from the query
(`--refine-report-sites=all`, `MARCH_REFINE_DUMP`), fix, and add the two functions above as tests.

Related, once this works: `List.map` (`len(_) == len(xs)`) and `List.zip` / `List.zip_with`
(`len(_) == min(len(xs), len(ys))`, or `len(xs)` under `len(xs) == len(ys)`) have no length
contracts, so a `zip`-built list cannot carry `Vec(_, n)` from the stdlib.

## Fixed 2026-12-13 (the call site)

The missing fact was the parameter's own promise. The query for `need(n - 1, xt)` held the
narrowing `len$xs == len$xt + 1` and nothing about `n`:

```
(assert (= len$xs (+ len$xt 1)))
(assert (not (= len$xt (- n 1))))
```

A refined list parameter is in scope at the measure-only marker, and its promise is loaded
by `load_scope_measure_facts` (`lib/refinecheck/refine_call.ml`) when something reads
`len$<name>`: a bare-name actual, a `Cons` tail, a substituted contract. A path condition
did not. Here `xs` is no actual of the call (the actual is `xt`), so the only mention of
`len$xs` was the narrowing in the path, and `len$xs == n` was never asserted.

Fix: `path_resolve_measure` loads the name's scope facts before it returns `len$<name>`,
under the same guards the other readers use (not a string, not a recursion variable). It
only adds a hypothesis the function's own signature promises about that value, over the
same symbol; `scope_shadow` already retires the entry when the name is rebound.

Results on the programs above:

- `tl` proves. `Cons(_, Cons(_, r)) -> need(n - 2, r)` proves.
- The wrong call `need(n, xt)` was undecided and is now a reported violation, with the
  counterexample `len(xs) = 1`, `len(xt) = 0`, `n = 1`.
- A weaker promise (`len(_) >= n`) and an unrefined list stay undecided. A list rebound
  before the `match` stays undecided.
- `tail_len`'s recursive call proves.

Still open: `tail_len`'s RETURN `{Int | _ == n}` is undecided. The postcondition check
does not load `len` from a list parameter's promise (`Refine_post.scope_facts` skips it on
purpose). Filed as `specs/todos/2026-12-13-refine-post-list-length-param-promise.md`.
The stdlib length contracts for `List.map` and `List.zip` (the "Related" paragraph) are
not added here either; they are in that todo.

Tests: group `gap-list-length-param` in `test/test_refinecheck.ml` (7 cases; 4 fail
without the fix).
