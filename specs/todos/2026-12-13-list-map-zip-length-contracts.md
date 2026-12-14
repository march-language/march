`[P3]` `List.map`, `List.zip` and `List.zip_with` declare no length contract.

Split from `specs/progress/2026-12-13-refine-post-list-length-param-promise.md`.

`List.map` should promise `len(_) == len(xs)`, `List.zip` / `List.zip_with`
`len(_) == min(len(xs), len(ys))`. Without them a list built by these functions cannot be
passed where `{List(a) | len(_) == n}` (`Vec(a, n)`) is required. The checker can now prove
such a contract for a function written as a `match` on its list parameter (hand-written
`count` proves `_ == len(xs)`); the stdlib versions go through accumulators and `reverse`,
so each needs its helper's contract first.

Also open: a nested pattern arm (`Cons(_, Nil) -> 1` against `{Int | _ == n}` with
`len(xs) == n`) gets only `len(xs) > 0`, so it stays undecided.

Done when `List.map(xs, f)` is accepted for a `{List(b) | len(_) == len(xs)}` result with no
`@[assume]`, and the stdlib sweep's proved count does not drop.
