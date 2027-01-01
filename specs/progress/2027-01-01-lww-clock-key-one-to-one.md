`CRDT.LWWRegister.merge`: the clock key is one-to-one (2027-01-01)

Found while proving the merge laws (`specs/progress/2027-01-01-lww-register-laws.md`, case 2 of
`specs/progress/2027-01-01-lww-register-ties.md`).

**The bug.** `merge` decides between two concurrent writes by clock sum, then by a key of the
clock, then by the value's text. The key was `actor:count` joined with commas, with the actor
names written as they are. An actor named `p:1,q` with count 2 gave the same text as the two
actors `p` with 1 and `q` with 2, so two different clocks could have one key. With equal values
the two registers tied, and `merge` keeps its first argument on a tie:

```march
let ca = VectorClock.advance(VectorClock.advance(VectorClock.advance(VectorClock.new(), "p:1,q", 2), "r", 1), "s", 1)
let cb = VectorClock.advance(VectorClock.advance(VectorClock.advance(VectorClock.new(), "p", 1), "q", 2), "r:1,s", 1)
let ra = CRDT.LWWRegister.new("same", ca)
let rb = CRDT.LWWRegister.new("same", cb)
CRDT.LWWRegister.equal(CRDT.LWWRegister.merge(ra, rb), CRDT.LWWRegister.merge(rb, ra))
-- before: false (interpreted and compiled)      after: true (interpreted and compiled)
```

**The fix.** `clock_key` writes each name through `key_name`, which writes `%`, `:` and `,` as
`%25`, `%3A` and `%2C`. The `:` and `,` of the key are then never part of a name, so the key
can be read back into the sorted list of non-zero entries: two clocks with one key have the
same count for every actor. A name with none of the three characters is written as before, so
every clock whose names are plain compares exactly as it did (checked by the probe: plain names
and plain counts give the same winners before and after).

**Tests.** Two cases in `test/stdlib/test_crdt.march` (the clocks above, and a name that
already holds `%3A`), which fail on the old key.

**Not proved.** That the key is one-to-one is argued above, not proved by the checker: the key
is built with `String.join`, `String.replace_all`, `List.sort_by` with a closure and
`int_to_string`, and the checker has no theory of what those return. The laws of `merge_by`
take the key as any function, so they hold before and after; `merge_by_commutes` keeps its
condition `tied_by` until a tie implies equal registers (case 1 of the todo is still open).
