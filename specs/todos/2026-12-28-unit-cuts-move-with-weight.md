`[P3]` An edit that changes a function's size sometimes moves a unit boundary (2026-12-28)

A split dev build cuts the program at exact shares of its TIR weight (`Llvm_units.partition`,
`Count n`). A function that grows moves every cut a little, and now and then a neighbour changes units:
then two more units are emitted and compiled for each cut that moved.

Measured on forgepm (8 units, 4 cores), 10 to 37 statements added to one handler, object-store hits:

| statements added | 12 | 15 | 19 | 24 | 30 | 37 | mean `clang-units` |
|---|---|---|---|---|---|---|---|
| today | 5 | 5 | 5 | **2** | 5 | **3** | 1.98 s |
| cuts anchored on names | 5 | 5 | 5 | 5 | 5 | 5 | 1.85 s |

The second row was tried and dropped: each cut went to the function whose name has the smallest digest
within an eighth of a unit's share of the balanced place. It never moved a cut (in a simulation of
3,000 functions and 200 edits, 0 of 1,600 units changed members, against 707 today). But its units are
less equal, so the usual edit, which moves no cut today either, compiled about 0.25 s slower, and the
two effects nearly cancel.

Worth another look if units get smaller or more numerous, or together with a rule that keeps them
equal: for example, keep last build's cuts from the store while they stay within some balance (but then
the output depends on cache state, which `scripts/determinism-oracle.sh` forbids).

**Added functions (2027-01-01).** The table above is for an edit that changes a function's size. An edit that
adds a function costs more. On forgepm, one small private function added near the front moved one function
across each of the six cuts between units 1 and 7, and all 8 units were compiled; apart from the moved
functions those units were unchanged. A public function added in the same place moved one cut. Over 24 real hunks from forgepm's
history, each undone at HEAD, a build compiled 4.75 of 8 units on average
(`2026-12-26-pre-emit-key-hashes-signatures-and-types-whole.md` has the method). How much of that is moved
cuts was not measured.
