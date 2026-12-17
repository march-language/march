# `[P3]` `BigInt.from_int(int_min_value())` panics (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

"attempt to subtract with overflow", from `0 - n` at `stdlib/bigint.march:325`. Build the
magnitude without negating the Int (for instance from `-(n + 1)` plus one).
