# `Map`: an invariant over the whole trie

**Done:** 2026-12-31. `stdlib/map.march`, `stdlib/hamt.march`. No checker change, no change to
`Map`'s runtime code. Follows `2026-12-31-map-lookup-laws.md` (the path of one hash).

## What is proved

45 new lemmas in `stdlib/map.march` and 16 in `stdlib/hamt.march`, from the code, with no
`@[trusted]`, no admitted lemma and no new `@[assume]`. `cmp` is any pure function and the key
type is any type.

**The invariant** is `Map.well_formed(m, cmp)`. For a node it is `wf_from(node, path, level,
slot, cmp)`, where `path` is the list of slots that lead to the node (innermost first) and
`level` its depth:

- a leaf holds the hash of its key (`key_hash`), and that hash took the slots in `path`;
- a bucket holds a 30-bit hash that took the slots in `path`, every key in it has that hash,
  and no two of its keys are equal under `cmp`;
- a branch is above level 6, its bitmap has 32 slots (`0 <= bitmap < 2^32`), its child list
  has one child per occupied slot, and the child of each occupied slot `s` satisfies the
  invariant with `s` added to the path.

One function does both recursions: it walks the slots of a branch from `slot` to 31 and goes
down into the child of each occupied one. Its metric is `(7 - level) * 33 + 32 - slot`.

**The laws of a map:**

- `Map.empty_well_formed`: the empty map satisfies the invariant.
- `Map.insert_keeps_well_formed`: `raw_insert` keeps it, for a key that is equal to at most one
  stored key of its hash (`Map.one_match`).
- `Map.remove_keeps_well_formed`: `raw_remove` keeps it. No condition.
- `Map.well_formed_paths`: the invariant gives `path_valid(m, key)` for every key, the
  condition of the lookup laws of stage 1.

**Under them** (`pfn`, at a node): `wf_path_ok` (the invariant gives `path_ok` for every hash
on the node's path), `wf_child_from` (it holds of the child of every occupied slot),
`wf_replaced_from`, `wf_widened_from`, `wf_narrowed_from` (a branch after one child is
replaced, added, taken away), `split_wf`, `insert_keeps_wf`, `remove_keeps_wf`,
`bucket_insert_ok`, `bucket_remove_ok`, and `wf_lone`: the only child of a branch, when it is a
leaf or a bucket, satisfies the invariant one level up. `node_remove` puts such a child in the
place of its branch, which is the case `path_ok` could not reach.

**In `Hamt`:** `bitmap_rank_step` (the rank of the next slot is one more exactly when this slot
is occupied), `bitmap_rank_all` and `bitmap_rank_top` (the rank of slot 32 of a 32-slot bitmap
is its popcount), `bitmap_set_below`, `bitmap_set_32`, `bitmap_clear_range`,
`bitmap_rank_clear_higher`, `bitmap_rank_clear_lower`, `bitmap_popcount_clear`, and
`list_insert_at_nil`, `list_insert_at_front`, `list_insert_at_back`.

## How

- **A path is a list of slots, not a number.** `on_path(h, path, level)` says the hash `h`
  took those slots. A child's path is `Cons(slot, path)`, so no proof builds a hash prefix
  with shifts, and "a leaf pulled up one level is still in its place" is one unfolding of
  `on_path`.
- **`insert` needs a condition, `remove` does not.** `coll_insert` replaces the first entry
  equal to the new key. If the key is equal to two entries that are not equal to each other
  (an equality that is not transitive), the second stays beside the new key and the bucket
  holds two equal keys. `one_match` rules that out for the one key inserted; there is no
  quantifier over keys to say "equality is transitive" once.
- **Which slot holds the lone child.** `wf_from` walks slots, and `node_remove` finds the lone
  child by its index in the list. `low_slot(b, s)` is the first occupied slot from `s` up, and
  `low_slot_found` shows it exists and has rank 0. This is why the invariant bounds the bitmap
  by `2^32`: a set bit above slot 31 would count as a child that no slot leads to.
- **A branch after a change** is three inductions over the slot number, one per change
  (`wf_replaced_from`, `wf_widened_from`, `wf_narrowed_from`): a lemma cannot take "for every
  other slot the child is the same" as a condition.
- **A lemma that takes a bucket apart** names the head's key and value with the ghost
  functions `pair_key` and `pair_val` and the fact `pair == (pair_key(pair), pair_val(pair))`.
  A tuple pattern in a lemma body gives no equation (item 10 of
  `specs/todos/2026-12-30-lemmas-over-functions-limits.md`).
- **`==` on a key cannot be written in a ghost function**: at a type variable it means the
  type's own `Eq`, which has no meaning in the logic. So "no key twice" is said with the
  comparator's equality, and the invariant takes `cmp`.

## What is not proved

- Lookup after `remove` in a whole trie, `entries` against `get`, and the lookup law of
  `merge_with`: `specs/todos/2026-12-31-map-global-invariant.md`.
- `one_match` from the invariant, for a transitive equality: transitivity cannot be stated.

## Tests

`reflect-stdlib-list`: 13 planted bugs (7 in the code of `map.march`, 2 in the invariant, 4 in
`hamt.march`), each of which must break named laws; 8 new names in the control case (an edit
of a comment leaves them proved); 28 new names in the manifest-admission case.

## Numbers

`--check`, private `HOME`, fresh directory, three runs, on an idle machine; the stdlib of the
starting branch against this one, same compiler.

| program | before (s) | after (s) |
|---|---|---|
| no `Map` | 4.63, 4.69, 4.70 | 4.86, 4.78, 4.80 |
| builds a `Map` | 6.73, 6.84, 6.90 | 7.24, 7.20, 7.10 |
| `derive Hash` | 4.84, 4.85, 4.94 | 5.11, 5.09, 5.03 |

`--check --stdlib-source stdlib/map.march` (proves every `Map` and `Hamt` lemma): 13 s before,
43 s after. 463 rows proved, none skipped or violated.

No runtime code changed, so there is no benchmark or leak run for this part.
