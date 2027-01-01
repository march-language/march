`[P2]` Lemmas over functions: what is still missing (2026-12-30)

After `specs/progress/2026-12-30-lemmas-over-functions.md`.

1. **A law can be applied to one function only inside a lemma.** Done 2027-01-01 for a name
   written in a lemma (`specs/progress/2027-01-01-named-function-values.md`): a reflected
   function's name, or the name of a function that only curries one, is a constant whose
   applications are the function's calls. Still missing, and what keeps the `Map` laws away
   from `VectorClock` and `CRDT`:
   - **A name in a reflected function's body.** `VectorClock.merge` is
     `Map.merge_with(ma, mb, <lambda>, Map.str_cmp)`; it is not reflected (R7), so no theorem
     can mention it. The same constant would do, with the joining lambda lifted to a named
     function. It is wider than the lemma case: the function then appears in ordinary
     refinement checks too.
   - **A program's call of a lemma with a function** still gives no facts (needs an equation
     between a specialised call `g[site](xs)` and `g(xs, const)`).
   - **`Map.str_cmp` and `Map.int_cmp` have no parameter types** and compare with `<` through
     `Ord`, so they are not of the curried shape. They need
     `fn str_cmp(a : String) : String -> Bool do fn b -> str_lt(a, b) end` over a first-order
     `str_lt`.
   - **Item 9 below** (a polymorphic function at `String`): every `Map` law is polymorphic
     in the key and both modules use `String` keys.
   - Then, per comparator, inductions over the trie that prove the conditions of the `Map`
     laws (`one_match`, `unbridged`, `merge_steps`): a transitive equality cannot be a
     hypothesis of a lemma for every comparator.
2. **A theorem cannot hold a lambda** (`map(map(xs, f), g) == map(xs, fn x -> g(f(x)))`).
3. **A local `fn` that captures a function and also anything of a polymorphic type** stays out: a
   capture's type must be `Int`, `Bool`, `String`, a list of those, or a function
   (`plain_capture_ty`). `Hamt.collision_insert` and `Hamt.collision_remove` wait on it, and with
   them `hamt_remove`.
4. **Two levels of local `fn`** (`merge_sorted`, `detect_runs`, `timsort_by` in `Sort`) and the loops
   with no metric (`heap_merge_h`, `introsort_go`, `enforce_invariants`) still block the other sorts.
5. **A function that takes a function and can panic** has no definition for any function
   (`partial_ok`), for example `Sort.heap_extract_min`.
6. **`SortedSet.tree_insert` and `tree_delete`** call `compare_by`, which is `@[assume]`, so they are
   not defined for any comparator. `OrderedMap` has the laws.
7. **`Array`: no law about `get` after `set` or `push` yet.** `get` is reflected; the update walk
   (`trie_update_down`, `insert_down`, `pop_down`) needs the same metric and `lst_set`,
   `lst_replace_nth`, `lst_snoc` lifted out of their polymorphic captures. Comments in the module
   record leaks from other shapes of that code, so run `array_trie_drop_leak_probe` on each step.
8. ~~**`Hash(k)`** has no meaning in the logic~~ Done 2026-12-31: `hash(x)` is an unknown
   function of `x`, and a `when Hash(k)` clause no longer keeps a function out
   (`specs/progress/2026-12-31-map-lookup-laws.md`).
9. **A polymorphic function at `String`.** `fn zero(x : a) : Int do 0 end` with
   `zero(s) == 0` for `s : String` is `unreflectable-predicate` (found 2026-12-31). A
   function written at `String` works. Measured 2027-01-01: the refusal is the sort gate
   (`wellsorted` in `lib/refinecheck/refine_encode.ml`), which wants an `Int`-like term
   wherever a parameter's sort is not `String`. It also drops, silently, the fact of a lemma
   called with a `String` at a parameter of type `k`. Inside a reflected function's body the
   call works (the instance `zero@Str` is made). With the gate bypassed in an experiment,
   `pick(a, b) == a`, a curried comparator at `String`, and an inductive polymorphic lemma
   applied at a `String` all proved, and the control without the lemma call stayed unproved.
   The fix is to let a `String` term stand at a type-variable parameter when every parameter
   of that variable agrees, and to treat the result as `String` when the result is that
   variable. Not done: it changes what the checker accepts and needs its own controls.
10. **A tuple bound by `let` or by a nested pattern in a lemma body** gives the proof no
    equation between the tuple and its parts (`let (k, v) = pair`, `Cons((k, v), rest) ->`),
    and a `match` on a call gives none between the call and the pattern. Workaround: take the
    list as a lemma parameter with `np != f(..) ||` in the theorem, and let the solver read
    the parts from the constructor (`remove_bucket_get_at` in `stdlib/map.march`).
11. **A recursive lemma whose proof does not go through is reported as `invalid_lemma` (L4,
    "cannot prove the recursion terminates")**, with no row for the path that failed, when
    the failure is elsewhere (a query over the unfolding budget, a callee not admitted).
    `MARCH_REFLECT_DEBUG=ih` and `=budget` say which.
12. **A lemma that recurses although its theorem proves without the recursion** is admitted
    in the first round and never gets a termination certificate, so a recursive lemma that
    reaches it may not use its induction hypothesis in a run that proves both (the run that
    writes the manifest). `Hamt.bitmap_set_nonneg` was written as an induction and kept
    `Map.split_path` and `Map.insert_keeps_path` out of the manifest until its body became
    `()`. `MARCH_REFLECT_DEBUG=ih` names the lemma.
13. **A lemma that reaches `hash` is proved again in a program with its own `Hash` impl.**
    The manifest's digest of a lemma covers every file its calls can reach, and a call of
    `hash` reaches every `impl Hash` (and, in an entry module that declares a function named
    `hash`, that function: there the call is ambiguous, `Map.key_hash` is not reflected and
    the six `Map` laws that name it are skipped, as when `stdlib/iolist.march` is the entry).
    `hash` is an unknown function in the logic, so no impl's body can matter to the proof:
    the digest could leave those edges out. Cost today: six lemmas, about 0.1 s of a 6 s
    `--check`.

