# Partial functions in the logic: what is still out of reach

Logged 2026-12-25, after `specs/progress/2026-12-25-reflect-partial-functions.md`.

1. **`Random.range` is still not reflected.** The `panic` on `lo > hi` no longer blocks it.
   It is now stopped by `R6:calls int_wrapping_sub` (item 4 of
   `2026-12-24-refine-int-builtins-limits.md`), and behind that by `range_wide` and
   `range_full`, which retry until a draw fits and have no termination metric (R2). So
   "`range(rng, lo, hi)` lands in `[lo, hi]` when `lo <= hi`" is still stated only on the
   helper `span_pick` (the narrow branch). The wide branches accept a value only inside an
   `if` that checks the bound; a return contract on them (a postcondition, not a lemma) is
   the likely way to state it.
2. **A recursive function that uses the result of its own call.** `f(x) = g(f(a))` where `f`
   can panic has no equation on that path: the path needs "`f(a)` returns", and a recursive
   function has no closed condition for that beyond its non-recursive paths. Only a path
   whose result IS the call is kept. A function with a parameter contract that rules every
   panic out could use the contract as that condition, if the checker proved
   "contract implies no panic" once per function (an induction over the function's own
   recursion). `List.chunks` and most of `Stats` wait on this or on a second blocker.
3. **An inner call unfolds only when the facts decide its branch as written.** With the
   hypothesis `x >= 0` and the test `x < 0`, a law about `plus(x) = pos(x) + 1` needs
   `assert pos(x) == x + 1` in its body first. `Refine_reflect.decide` is syntactic by design
   (D13); reading `>=` against `<` there would remove the need. It was left alone so that no
   existing query changed.
4. **A proof cannot bind the result of a partial call.** `let y = List.head(xs)` in a lemma
   body is refused (L2); write the call inside the `assert`. Allowing it needs the checker to
   treat such a `let` in a proof as a definition (`y == head(xs)`) and not as a program call
   that carries the callee's contract.
5. **`len(xs) > 0` does not give `xs` is a `Cons`** in a query, so the accessor laws split on
   `xs` in their proof. This is older than the change (a total `is_some(head_opt(xs))` fails
   the same way).
6. **`Deque`'s cached count is not tied to its two lists** by the type, so
   `Deque.peek_front_is_head` needs both `size(d) != 0` and non-empty contents, and there is
   no `peek_back` law in terms of `List.last` yet (it needs `last` of an `append`).
7. **Found, not caused, by this work:** `march --check --reflect-parity stdlib/random.march`
   reports `span_pick MISMATCH at (1, 1, 4611686018427387903) the interpreter returns 2, the
   logic 0`, with `MARCH_REFLECT_PARTIAL=0` too. It comes from `claude/int-builtins-in-logic`
   (`int_mod` in the parity evaluator, or in the encoding, when `hi - lo + 1` is the largest
   Int). It should be looked at before that branch's `span_pick` laws are relied on.
8. **A callee called outside its own contract.** A reflected function with refined
   parameters has no equation outside them, but a caller's equation is not guarded by the
   callee's contract: `fn f(x) do let _ = g(x) \n 5 end` gives `f(x) == 5` even where `g`'s
   contract fails (and `g` might divide by zero there). This is older than the change; the
   callee guard added here covers functions that can panic, not contract violations.
9. **z3 stops answering on a Float function with a `len` refinement.** Older than this
   change, and the reason a function that can panic and has a `Float` in its signature is
   still refused. With `MARCH_REFLECT_PARTIAL=0`:
   ```march
   mod T do
     fn mn(xs : {List(Float) | len(_) > 0}) : Float do
       match xs do
       Nil -> 0.0
       Cons(h, _) -> h
       end
     end
     fn need(xs : {List(Float) | len(_) > 0}) : Int do 1 end
     fn caller(lst : List(Float)) : Int do
       let a = mn(lst)
       need(lst)
     end
   end
   ```
   `march --check` takes about 4 minutes and prints `solver_unavailable` ("2 of 562 queries
   got no answer"). The same program over `List(Int)` takes 13 seconds. The query holds
   `fp.eq a (mn lst)`, the guarded equation of `mn`, the `len` axioms of `List(Float)`, and
   a goal that is not provable; z3 4.16.0 does not stop at its `rlimit` there. Until this is
   fixed, lifting the `Float` exception would put `Stats.min_val` and `max_val` in that
   state for every caller that passes a list it cannot show non-empty.
