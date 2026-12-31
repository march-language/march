`[P2]` Lemmas over functions: what is still missing (2026-12-30)

After `specs/progress/2026-12-30-lemmas-over-functions.md`.

1. **A law cannot be applied to one function.** `Sort.insertion_sort_in_order(xs, my_cmp)` gives a
   program no facts. It needs a constant for a named reflected function, the equation
   `apply(const, x) == my_cmp(x)`, and an equation between a specialised call `g[site](xs)` and
   `g(xs, const)`. The termination graph must count naming a function as calling it, or
   `h(n) = g(n, h) + 1` gets an equation although it never returns.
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
8. **`Hash(k)`** has no meaning in the logic, which `Map.get` after `Map.insert` needs
   (`2026-12-25-hamt-map-law-blockers.md`).
