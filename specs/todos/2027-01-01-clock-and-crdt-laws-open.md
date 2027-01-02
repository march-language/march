`[P2]` VectorClock and CRDT laws that are still open (2027-01-01)

After `specs/progress/2027-01-01-vector-clock-crdt-merge-laws.md`.

1. **`VectorClock.new`, `get`, `increment` and `advance` are not reflected**, so nothing is proved
   about them: not that they keep the map well formed, not that `increment` raises one count by
   one, not that they keep counts non-negative (`counts_at`). They call `Map.empty`, `Map.get_or`
   and `Map.insert`, whose contracts about `keys` are `@[assume]`, and a function with an assumed
   contract is never reflected (R9). The same holds for `GCounter.new`, `increment`, `add` and
   the `PNCounter` operations. So `merge_dominates` is stated under `counts_at`, and that every
   clock the module builds satisfies `well_formed` and `counts_at` is an argument in prose.
   Two ways out: let these functions call `Map.raw_get` and `Map.raw_insert` (the code `Map.get`
   and `Map.insert` run; it needs a non-assumed `Map` constructor for the empty map), or prove
   the `keys` contracts of `Map` from the trie and drop the `@[assume]`.
2. **`CRDT.LWWRegister.merge`**: commutative, associative and idempotent follow from `later`
   being a total order. `later` reads `VectorClock.sum` and `VectorClock.entries` (`Map.fold`,
   not reflected at a lambda) and `to_string` of the value. Not attempted.
3. **`CRDT.ORSet.merge`**: joins tag lists with a lambda that appends and removes duplicates,
   then filters dead tags in a fold over `Map.to_list` with `Map.insert`. Equality of the result
   is set equality of tag lists. Not attempted.
4. **Int keys.** `Map.int_cmp` is typed and curries `Map.int_lt`, but the `str_*` laws have no
   `int_*` twins. The proofs are the same with `a == b` read from `!(a < b) && !(b < a)` on Int.
5. **The counters' own `merge`**: see `specs/todos/2027-01-01-same-named-types-in-predicates.md`.
