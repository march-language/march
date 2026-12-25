# Decimal: proved arithmetic, order and rounding

**Done:** 2026-12-25.

`stdlib/decimal.march` had 9 lemmas, all of them field readers (`mul_fields`, `abs_fields`, ...)
or `@[symbolic]` restatements. It now has 44 more, all proved and all in `stdlib/lemmas.verified`.
They say what the arithmetic computes, not how it is written.

## The value model

A `Decimal(c, s)` stands for `c / 10^s`. The laws avoid division with one ghost function:
`scaled_to_dec(d, s)` is the coefficient `d` has when it is written with `s` decimal places
(`s >= scale(d)`), that is `coefficient(d) * ten_pow_dec(s - scale(d))`. Two decimals have the same
value exactly when they agree at a common scale. `ten_pow_dec(n)` is the recursive power of ten
(1 for `n <= 0`). The other ghost functions are `common_scale_dec`, `order_of_dec` (the sign of
`x - y`), `round_error_dec` and `half_up_error_dec`.

All laws are about mathematical integers: they hold whenever no intermediate result overflows
`Int`.

The ghost functions end in `_dec` because a ghost function's short name is reserved in every
program that is compiled with the stdlib (item 9 of the todo below): a user function named
`order_of` would otherwise stop compiling.

## Refactor (behaviour kept)

- `pow10`'s nested square-and-multiply loop `go` is the private top-level `pow10_go`, so a
  lemma can name it.
- The rounding arithmetic of `round` (remainder, first dropped digit, the +1 or -1) is the
  private `round_coef(coef, divisor, half_divisor)`. It starts with
  `if divisor <= 0 || half_divisor <= 0 do coef else ...`: the branch is never taken (both are
  powers of ten) and is the only new run-time code. It made `round` readable by the checker:
  before, `round` was refused because it divides by a value nothing showed to be non-zero.

Checked: two scratch programs (19 lines of add/sub/compare/round/mul/div over scales 0 to 15;
2060 lines of `round` over 41 coefficients, ties, negative values and `places` from -3 to 4,
plus `div_round`) print byte-identical output before and after the change, in the interpreter
and in an `--opt 2` binary. `test/stdlib/test_decimal.march` passes (2550 tests).
`unit-stability` pins did not move.

## What is proved

Powers of ten:

- `pow10_go_value` (private): the loop returns `acc * b^e`. `pow10_is_ten_pow`: so
  `pow10(n) == ten_pow_dec(n)`. `scale_up_value`: `scale_up(c, n) == c * ten_pow_dec(n)`.
- `ten_pow_add`, `ten_pow_positive`.

Alignment and exact arithmetic:

- `align_keeps_values`: `align(a, b)` is both coefficients at the larger scale, and that scale.
- `scaled_to_rescale`: more places multiply the coefficient by that power of ten.
- `add_exact`, `sub_exact`: at any common scale the coefficient of the sum (difference) is the
  sum (difference) of the coefficients. `add_at_own_scale`, `sub_at_own_scale` give the scale.
- `mul_exact`: `scaled_to_dec(mul(a, b), s + t) == scaled_to_dec(a, s) * scaled_to_dec(b, t)`.

Order:

- `compare_by_value`: `compare(a, b)` is the order of the coefficients at any common scale.
- `compare_reflexive`, `compare_antisymmetric`, `compare_transitive` (`<=` and `==`),
  `order_swap` (`eq` symmetric, `lt(a, b) == gt(b, a)`).

Algebra:

- `add_commutative`, `add_associative`: the same `Decimal`, scale included.
- `compare_add`: adding the same decimal to both sides keeps the order (so `add` respects `eq`).
- `sub_add_cancel`: `eq(add(sub(a, b), b), a)`.
- `mul_distributes`: `eq(mul(a, add(b, c)), add(mul(a, b), mul(a, c)))`.

Rounding:

- `round_coef_half_up` (private): for a divisor that is ten times the half divisor, what
  `round_coef` leaves over is at most half the divisor either way, and a tie goes away from zero.
  That pins the result: it is the half-up rounding.
- `round_within_half_unit`: for `places >= 0`, `round` keeps a decimal that already fits;
  otherwise the result has `places` places and is within half a unit of the last kept place.
- `round_to_power_of_ten`: the same for `places < 0` and a non-negative scale; the result is a
  whole number.

## Shape of the proofs

When `Decimal` is loaded as a library, the checker still walks the bodies of its lemmas, and an
obligation whose term reaches an `Int`-recursive function (`ten_pow_dec`, `pow10_go`) is counted as
skipped there (CI's `conformance` job caps the stdlib's skips). So the proofs create no such
obligation: the private helper lemmas take their hypotheses in the theorem
(`if h do ... else true end`) and not as refined parameters, no proof uses `assert ... by`, and a
proof calls a refined public lemma only through its private `_if` twin (`ten_pow_add_if`,
`scaled_to_rescale_if`, `add_exact_if`, `sub_exact_if`, `mul_exact_if`, `compare_by_value_if`).
That also keeps the proofs out of the cross-platform verdict comparison: the four preconditions
left inside a proof follow from an enclosing `if` or a parameter refinement, with no definition
in their unsat core (item 12 of the todo). `--stdlib-source --refine-report
stdlib/list.march` shows 79 skipped with and without this change.

## Tests

`test/test_refine_stdlib_list.ml`, group `reflect-stdlib-list`: 16 mutation tests. Each replaces
one line of `decimal.march` with a plausible slip (an odd exponent step that drops its factor,
a shift taken the wrong way round, a difference taken backwards, a comparison of raw
coefficients, a tie that rounds toward zero, ...) and the named lemma must stop proving. The
admission test lists the Decimal lemmas that show a row in every program.

`test/refine_audit/*.baseline`: every `(user + stdlib)` count is up by 57 (44 theorems and the
refined parameters of the public lemmas); `stdlib_decimal` user code is 67.

## Not proved

See `specs/todos/2026-12-25-refine-limits-found-by-decimal.md`: `div` and `div_round` (they
call `panic`), `from_string` / `parse` / `to_string` (strings), and the checker limits that
shaped the proofs.
