`[P2]` `CRDT.ORSet`: two documented laws that do not hold (2027-01-01)

Found while proving the merge laws (`specs/progress/2027-01-01-orset-merge-laws.md`). Both run
the same interpreted and compiled, and with the standard library as it was before.

## 1. `merge(s, s)` is not `s` when one tag was given to two elements

`merge`'s doc comment says "idempotent (`merge(s, s)` is `s`)". `add` says its tag "should be
unique per add" but does not check.

```march
let s = CRDT.ORSet.add(CRDT.ORSet.add(CRDT.ORSet.new(), 1, int_to_string, "t"), 2, int_to_string, "t")
let r = CRDT.ORSet.remove(s, 1, int_to_string)     -- tombstones "t"; element 2 still holds "t"
CRDT.ORSet.contains(r, 2, int_to_string)                          -- true
CRDT.ORSet.contains(CRDT.ORSet.merge(r, r), 2, int_to_string)     -- false
CRDT.ORSet.equal(CRDT.ORSet.merge(r, r), r)                       -- false
```

`remove` tombstones the tags of the key it removes and leaves the other keys alone, so a
tombstoned tag stays stored under element 2. Every `merge` drops it (`merge_self` proves
exactly this: `merge(s, s)` holds the keys that have a tag that is not tombstoned). So
`contains(r, 2)` answers `true` on this replica until its next merge, and `false` after.

What a fix needs: `remove` (or `add`) has to keep "no stored tag is tombstoned". Either
`remove` also drops the removed tags from every other key (a walk over the map), or `add`
refuses a tag that some key already holds, or `contains` reads only tags that are not
tombstoned (then `merge` changes nothing a reader sees).

## 2. `elements(merge(a, b))` and `elements(merge(b, a))` differ when a key holds two elements

```march
let a = CRDT.ORSet.add(CRDT.ORSet.new(), 10, fn _ -> "k", "ta")
let b = CRDT.ORSet.add(CRDT.ORSet.new(), 20, fn _ -> "k", "tb")
CRDT.ORSet.elements(CRDT.ORSet.merge(a, b))     -- [10]
CRDT.ORSet.elements(CRDT.ORSet.merge(b, a))     -- [20]
```

`merge`'s doc comment says this ("On a key present in both, the element stored in `a` is
kept") and claims commutativity "on membership" only, so the code does what it says. But two
replicas that merge in opposite orders then hold different elements under one key for good:
the set does not converge in `elements` unless `to_key` is one-to-one on the elements ever
added. `add` has the same rule (a later add replaces the stored element).

What a fix needs: a rule that picks the element the same way on every replica (for example
the element of the smallest live tag), or a documented requirement that `to_key` is
one-to-one.
