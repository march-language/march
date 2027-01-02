`[P2]` VectorClock and CRDT laws that are still open (2027-01-01)

After `specs/progress/2027-01-01-vector-clock-crdt-merge-laws.md`.

1. ~~`VectorClock.new`, `get`, `increment` and `advance` are not reflected~~: done 2027-01-01
   (`specs/progress/2027-01-01-clock-and-counter-construction-laws.md`) by the second way out
   (the raw `Map` functions). Still open from this item: the `keys` contracts of `Map` are
   still `@[assume]` (see that note for why `get`'s cannot be proved as stated), and `ORSet`
   still calls the assumed functions.
2. ~~`CRDT.LWWRegister.merge`~~: done 2027-01-01
   (`specs/progress/2027-01-01-lww-register-laws.md`): associative and idempotent, commutative
   unless the order ties the two writes. The two cases where it does are closed
   (`specs/progress/2027-01-01-lww-register-ties.md`): the clock key is one-to-one, and
   `merge_ord` breaks a tie on `compare`. Open for `merge_ord`: associativity of
   `merge_ord_by` (it needs `above` transitive over three values, not stated), and that
   `merge_ord` IS `merge_ord_by` with `compare` (the checker does not read the lambda
   `merge_ord` passes; a named helper proves, but compiled code then cannot resolve
   `compare`: "ambiguous interface-method call").
3. **`CRDT.ORSet`**: the merge laws in membership and the laws of `add`, `remove` and
   `contains` for a key are done 2027-01-01 (`specs/progress/2027-01-01-orset-merge-laws.md`).
   Open: associativity of `merge`, `elements`, `size`, `equal`, and the two findings in
   `specs/todos/2027-01-01-orset-reused-tags.md`.
4. **Int keys.** `Map.int_cmp` is typed and curries `Map.int_lt`, but the `str_*` laws have no
   `int_*` twins. The proofs are the same with `a == b` read from `!(a < b) && !(b < a)` on Int.
5. ~~The counters' own `merge`~~: done 2027-01-01
   (`specs/progress/2027-01-01-counter-laws.md`). Open from it: `value(merge(a, b)) >= value(b)`
   (it needs "the sum of a map depends only on its lookups") and `value(c) >= 0`.
