# `[P1]` `Hamt.remove` can make a different key unreachable (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Same interpreted and compiled.

With an identity hash and keys `0` and `2^61` (equal in the low 35 hash bits, which is all the trie
uses): after `remove(0)`, `get(2^61)` is `None` while `size` is 1. Inserting `2^61` again gives two
entries for the same key. Expected `Some("big")`, and size 1 after re-inserting.

Cause: when a bucket shrinks to one entry, `hamt_remove` made `HLeaf(ch, ok, ov)` with the
bucket's hash, not the surviving key's own. Leaves were matched by full hash (`lh == h`), so the
survivor was no longer found.

`Map` and `HashMap` use the same code but mask hashes to 30 bits, so full and path hashes agree and
they are not affected.

## Fixed (2026-12-18)

Leaves are now compared by path, not full hash: `same_path(lh, h)` (stdlib/hamt.march:81) at the
three sites that matched a leaf, in `hamt_get` (line 231), `hamt_insert` (line 294) and
`hamt_remove` (line 346). A survivor whose stored hash differs from the removed key's in the high
bits is therefore still reachable. Pinned by test/stdlib/test_hamt.march.
