`[P2]` `Map`: what the invariant over the whole trie still has to buy (2026-12-31)

**The invariant itself is done** (`specs/progress/2026-12-31-map-trie-invariant.md`):
`Map.well_formed`, true of the empty map, kept by `raw_insert` and `raw_remove`, and it gives
`path_valid` for every key. **Items 1 and 2 below are done**
(`specs/progress/2027-01-01-map-remove-entries-merge.md`): lookup after `remove` in a whole
trie, `entries` and `to_list` against `get`, `fold` against `entries`, and lookup after
`merge_with` under a condition on every step of the merge.

Still open:

- **A law for one named comparator.** Every condition the laws carry (`one_match`, `unbridged`,
  `merge_steps`, `first_key`) is a fact for a comparator whose equality is `==`, such as
  `Map.str_cmp`, but a lemma may not name a function
  (item 1 of `2026-12-30-lemmas-over-functions-limits.md`). Until it can, no law reaches
  `VectorClock` or `CRDT`, whose functions pass `Map.str_cmp` and a lambda to `Map.merge_with`.
- **The merge laws of `VectorClock` and `CRDT`.** `Map.merge_with` is proved commutative,
  associative and idempotent one key at a time
  (`specs/progress/2027-01-01-merge-with-algebra.md`); applying that to `VectorClock.merge` and
  the CRDT merges waits on the item above. That a merge keeps the stored key of an entry
  (`first_key`) is a condition of the associativity law and is not proved.
- **`keys`, `values`** against `get` (folds with a closure; `keys` is also assumed), and the
  lookup laws of `merge`, `filter`, `from_list`, `map_values`.
- **Item 3 below** (`get`, `insert`, `remove` themselves; rule R9).

What follows is the plan as first written.

After `specs/progress/2026-12-31-map-lookup-laws.md`. The insert laws are proved with
`path_ok`, which is about the path of one hash. What that cannot give:

1. **`remove` in a whole trie.** `node_remove` pulls a lone leaf or bucket up one level when
   its sibling goes. The lookup laws for that case need the pulled-up node's hash to belong
   under the slot it was in, and "remove keeps the trie well formed" needs it to agree with
   the path at every level above. Both are facts about children off the removed key's path.
   Proved so far: one bucket, one leaf (`remove_leaf_get`, `remove_bucket_hit`, ...).
2. **`entries`, `fold`, `keys`, `to_list` against `get`.** "A key is in `entries(m)` exactly
   when `get` finds it" needs every leaf to be where its hash puts it, the stored hash to be
   the key's hash, and no key twice in a bucket. `Map.merge_with` walks `entries(b)`, so its
   lookup law for two maps waits on this.
3. **`get`, `insert`, `remove` themselves.** They carry `@[assume]` contracts about `keys`,
   and rule R9 keeps such a function out of the logic. The laws name `raw_get`, `raw_insert`,
   `raw_remove`. Either R9 lets the body of an assumed function be used where its contract is
   not, or the key-set contracts are proved from the invariant (the todo
   `2026-11-06-prove-map-set-contracts.md`).

What the invariant has to say: a predicate over a node and the list of slots that lead to it,
true of a leaf when its hash has those slots, of a branch when its bitmap and child list
agree and each child satisfies it with its own slot added. The child for a slot is found by
rank, so the predicate either walks the 32 slots beside the child list (recursion on the slot
number inside recursion on the tree: the checker has no lexicographic metric, a single `Int`
metric over level and slot works) or needs a "slot of the i-th child" function with its laws
against `bitmap_rank`. Then: `path_ok` follows from it for every hash on the path; insert and
remove keep it.

Also open: the same laws for `Set`, `HashMap` and `Hamt.hamt_insert` (same trie, own copies of
the code), and a way to say "equality is transitive" once instead of per pair of keys
(`unbridged`).
