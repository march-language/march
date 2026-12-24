# Proofs for stdlib loops where a bug is likely: BigInt digits, secure_compare, Merkle (2026-12-24)

## Why

A lemma is worth most where the implementation can be wrong in a way a few examples miss:
carry and borrow loops, and comparisons that must not stop early. `BigInt`'s only lemmas were
about signs; its digit arithmetic had none.

## What

### `stdlib/bigint.march`

`value_above(ds, 0)` (ghost) is the integer a little-endian base-10000 digit list stands for.
Proved, all private:

- `value_add_digits`: `value(add_digits(a, b)) == value(a) + value(b)`, for every pair of digit
  lists. No precondition: a limb and its carry always add back to the limb sum (`limb_split`).
- `value_mul_digit`: `value(mul_digit(a, d)) == value(a) * d`, for every list and limb.
- `value_sub_digits`: `value(sub_digits(a, b)) == value(a) - value(b)` for well-formed lists with
  `value(a) >= value(b)`. The induction (`value_sub_go`) shows the borrow at the end is 0.
- `value_normalize`: dropping leading zero limbs keeps the value.
- `limbs_add_digits`: the sum of two well-formed lists (every limb in `[0, 10000)`) is
  well-formed, so a carry is 0 or 1.

Public: the ghost functions `to_integer` and `sign_bit`, and the lemmas `to_integer_zero_one`
and `to_integer_negate`.

To make the loops reflectable they moved out of nested `go` functions into top-level `pfn`s,
with the same arithmetic:

- `rev_onto` and `drop_leading_zeros` (shared by `normalize`, `add_digits`, `sub_digits`,
  `mul_digit`).
- `add_go` recurses while both lists have limbs, then `add_carry` finishes the longer one. The
  old single loop was not structurally recursive when the first list ran out.
- `limb_carry(sum)` and `limb_low(sum)` hold the division, with the literal divisor `10000`: the
  checker reflects a division only when it can see the divisor is not zero, and it does not see
  through `base()`. They are also what lets a lemma pass the next carry as a pure term.
- `sub_go` uses `limb_head` / `limb_tail` in place of two `match` expressions bound by `let`.

### `stdlib/crypto.march`

`secure_compare`'s nested loop is now `diff_count` plus `count_extra` (top-level, structurally
recursive, same number of steps per character, no early exit). Proved: `diff_count_ge` (the
count never goes down), `diff_count_same` (equal inputs leave it unchanged) and
`diff_count_zero_equal` (it is unchanged only for equal inputs).

### `stdlib/merkle.march`

`size_leaves`, `size_leaf_hashes`, `size_positive`, `contains_root_hash`.

## Tests

`test/test_refine_stdlib_list.ml`, `impl_mutation_tests` (group `reflect-stdlib-list`): seven
mutants, each a plausible slip, each must break its lemma. Dropped carry, carry at the wrong
base, missing borrow, product without the carry-in, a compare that ignores a mismatch, a
compare that accepts a longer second input, a `size` that counts branches. The
manifest-admission case lists the new lemmas. `test/stdlib/test_bigint.march` (2574 tests)
passes unchanged.

## Not done, and why

Filed as `specs/todos/2026-12-24-lemma-blockers-bitwise-simd-bigint.md`.
