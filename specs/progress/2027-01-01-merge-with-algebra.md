# `Map.merge_with`: commutative, associative and idempotent, one key at a time

**Done:** 2027-01-01. `stdlib/map.march`. No checker change, no runtime change. Follows
`2027-01-01-map-remove-entries-merge.md`.

This is the part of "the merge laws of `VectorClock` and `CRDT`" that can be proved today. The
laws are about `Map.merge_with`, for any comparator and any joining function. They do not yet
reach `VectorClock.merge` or a CRDT's `merge`: see "What is not proved".

## What is proved

From the code, with no `@[trusted]`, no admitted lemma and no new `@[assume]`. Each law
compares lookups of one key `q`, never two maps: two tries with the same entries can differ in
the order inside a bucket.

- `Map.merge_with_commutes`: `raw_get(merge_with(a, b, f, cmp), q, cmp)
  == raw_get(merge_with(b, a, f, cmp), q, cmp)`, when `f(x)(y) == f(y)(x)` for the values `x`
  and `y` the two maps hold for `q` (nothing is asked of `f` when one map lacks `q`).
- `Map.merge_with_idempotent`: `raw_get(merge_with(a, a, f, cmp), q, cmp) == raw_get(a, q, cmp)`,
  when `f(x)(x) == x` for the value `a` holds.
- `Map.merge_with_associative`: merging `c` into the merge of `a` and `b`, or the merge of `b`
  and `c` into `a`, gives the same answer for `q`, when `f(f(x)(y))(z) == f(x)(f(y)(z))` for
  the three values (asked only when all three maps hold `q`).

Under them: `merge_opt_commutes`, `merge_opt_idempotent`, `merge_opt_associative` (the same
three facts about `Map.merge_opt`, the combination of two lookups), carried to maps by
`Map.get_after_merge_with`.

## Their conditions

Each law asks, besides the fact about `f`:

- every map satisfies the invariant (`well_formed`);
- every merge in the law is as `merge_steps` says, step by step;
- `q` is equal to itself and to at most one stored key of each map that is merged in
  (`one_match`);
- a map that is merged in and holds `q` stores it as the key itself (`first_key`). For
  associativity this is also asked of `merge_with(b, c, f, cmp)`: that a merge keeps the stored
  key is not proved.

All of them are facts for a comparator whose equality is `==`. None can be discharged for a
named comparator today.

## What is not proved, and why

- **Nothing about `VectorClock.merge`, `CRDT.GCounter.merge`, `CRDT.PNCounter.merge` or
  `CRDT.ORSet.merge` themselves.** Each is `Map.merge_with(ma, mb, <a lambda>, Map.str_cmp)`. A
  lemma may not name a function (`invalid_lemma (L2): it names Map.str_cmp as a value`) and a
  theorem cannot hold a lambda, so the laws above cannot be applied to those calls, and the
  conditions cannot be proved for `Map.str_cmp`. What is needed is item 1 of
  `specs/todos/2026-12-30-lemmas-over-functions-limits.md`: a named reflected function as a
  value in a lemma. With it, `cmp_eq(Map.str_cmp, a, b)` is `a == b` in the logic (the string
  order is total there), `one_match` and `unbridged` follow from the invariant by induction,
  and the three laws give commutativity, associativity and idempotence of those merges per
  key, with `f` the `max` of two `Int`s.
- **`VectorClock.merge` dominates both arguments** is the same law with `max(x, y) >= x`, and
  has one more condition worth knowing: `VectorClock.get` answers 0 for an actor the clock
  lacks, so `get(merge(a, b), k) >= get(a, k)` needs the other clock's entry for `k` not to be
  negative. Every clock built with `new`, `increment`, `advance` and `merge` has positive
  entries, but the type does not say so.
- **`CRDT.LWWRegister.merge`** does not use `Map.merge_with`; its `later` goes through
  `VectorClock.compare`, which is built on `Map.keys` and folds with closures, none of which
  is in the logic.
- **`CRDT.ORSet.merge`** rebuilds its map with `List.fold_left` over `Map.to_list` and a
  closure after two `merge_with` calls.

## Tests

`reflect-stdlib-list`: 3 planted bugs in `merge_val` and `merge_go`, each of which must break
the named algebra laws.
