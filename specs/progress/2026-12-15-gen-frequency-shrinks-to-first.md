`Gen.frequency` shrinks toward its first alternative (2026-12-15)

From `specs/todos/2026-11-05-test-report-followups.md` (that bullet removed; the file's other
items stay open).

`Gen.frequency` (`stdlib/gen.march`) picked with `Random.choice_weighted`, which leaves no
index in the shrink tree, so a failing case stayed on whichever alternative it drew. It now
draws one `Gen.int(0, total - 1)` over the sum of the weights and picks the alternative whose
range of `w` consecutive values holds the draw (`frequency_pick`). The pick is still
proportional to the weights, and the draw shrinks toward 0: the first alternative with a
positive weight, as `one_of` does. Negative weights and an all-zero list panic, as
`choice_weighted` did.

Values drawn for a given seed differ from before (the RNG is consumed differently).

Tests (`test/stdlib/test_gen.march`): a pick of the second alternative has the first among its
shrink children (fails on the old code), and a zero-weight first alternative is never picked.
`march --check --stdlib-source stdlib/gen.march` reports the same 4 hints as before.
