# `[P1]` `Hamt.remove` can make a different key unreachable (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Same interpreted and compiled.

With an identity hash and keys `0` and `2^61` (equal in the low 35 hash bits, which is all the trie
uses): after `remove(0)`, `get(2^61)` is `None` while `size` is 1. Inserting `2^61` again gives two
entries for the same key. Expected `Some("big")`, and size 1 after re-inserting.

Cause: when a bucket shrinks to one entry, `hamt_remove` (`stdlib/hamt.march:358`) makes
`HLeaf(ch, ok, ov)` with the bucket's hash, not the surviving key's own. Leaves are matched by full
hash (`lh == h`, lines 230, 293 and 345), so the survivor is no longer found.

`Map` and `HashMap` use the same code but mask hashes to 30 bits, so full and path hashes agree and
they are not affected.
