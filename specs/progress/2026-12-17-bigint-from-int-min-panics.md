# `[P3]` `BigInt.from_int(int_min_value())` panics (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

"attempt to subtract with overflow", from `0 - n` at `stdlib/bigint.march:325`. Build the
magnitude without negating the Int (for instance from `-(n + 1)` plus one).

## Fixed (2026-12-18)

`from_int` no longer computes `0 - n`. It splits limbs off `n` itself with `int_div` /
`int_mod` (both truncate toward zero, so a negative `n` gives remainders in `(-10000, 0]`)
and negates each remainder, which always fits. Tests in `test/stdlib/test_bigint.march`
("construction"): `from_int(int_min_value())` prints `-4611686018427387904`,
`from_int(int_max_value())` prints `4611686018427387903`, min + max + 1 is zero, and
multi-limb negatives (`-10000`, `-123456789`, `-9999`) round-trip. The min and min+max+1
tests panicked before the fix, interpreted and compiled.
