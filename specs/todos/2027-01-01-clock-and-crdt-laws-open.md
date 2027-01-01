`[P2]` VectorClock and CRDT laws that are still open (2027-01-01)

After `specs/progress/2027-01-01-vector-clock-crdt-merge-laws.md`.

1. ~~`VectorClock.new`, `get`, `increment` and `advance` are not reflected~~: done 2027-01-01
   (`specs/progress/2027-01-01-clock-and-counter-construction-laws.md`) by the second way out
   (the raw `Map` functions). Still open from this item: the `keys` contracts of `Map` are
   still `@[assume]` (see that note for why `get`'s cannot be proved as stated), and `ORSet`
   still calls the assumed functions.
2. ~~`CRDT.LWWRegister.merge`~~: done 2027-01-01
   (`specs/progress/2027-01-01-lww-register-laws.md`): associative and idempotent, commutative
   unless the order ties the two writes, and two cases where it does
   (`specs/todos/2027-01-01-lww-register-ties.md`).
3. **`CRDT.ORSet.merge`**: joins tag lists with a lambda that appends and removes duplicates,
   then filters dead tags in a fold over `Map.to_list` with `Map.insert`. Equality of the result
   is set equality of tag lists. Not attempted.
4. **Int keys.** `Map.int_cmp` is typed and curries `Map.int_lt`, but the `str_*` laws have no
   `int_*` twins. The proofs are the same with `a == b` read from `!(a < b) && !(b < a)` on Int.
5. ~~The counters' own `merge`~~: done 2027-01-01
   (`specs/progress/2027-01-01-counter-laws.md`). Open from it: `value(merge(a, b)) >= value(b)`
   (it needs "the sum of a map depends only on its lookups") and `value(c) >= 0`.
