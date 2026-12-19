# `[P2]` `Toml.parse` panics on large numbers and mishandles exponents (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

- `Toml.parse("a = 9223372036854775807")` and the valid float `a = 10000000000000000000.5`
  abort with "attempt to multiply with overflow" (`digits_to_int_go`, `stdlib/toml.march:423-427`,
  unchecked `acc * 10 + d`, also used for the integer part of a float). A parser must return
  `Err`, not panic. The minimum Int hits it too.
- `a = 1E-2` and `a = 1E+2` are rejected ("unexpected '-' after value"): the uppercase-`E`
  branch of `parse_exp_part` (`toml.march:450-452`) ignores the sign.
- `a = 1e`, `a = 1e+`, `a = 1.5e` parse as `TFloat(0.)`: the `None -> 0.0` fallbacks at
  `toml.march:472` and `:478` turn invalid input into zero.
- `a = +nan` is rejected while `nan`, `-nan` and `+inf` are accepted.

## Fixed (2026-12-18)

`digits_to_int` is gone. In `parse_number` (`stdlib/toml.march`) an integer is
`string_to_int(sign ++ digits)`, which is `None` past the Int range (both modes already agreed on
that range for a sign and plain digits), so `9223372036854775807` and `4611686018427387904` are
`Err("integer out of range")` and the minimum Int `-4611686018427387904` parses. A float is built
from its digit text, sign included, never from a converted Int: `10000000000000000000.5` parses,
and `-0.0` keeps its sign (it used to be `0.0 -. 0.0`, which is `+0.0`). `parse_exp_part` handles
`e` and `E` in one branch with an optional sign, and returns an error when no digit follows, so
`1e`, `1e+`, `1.5e` and `1E-` are errors; an empty fraction (`1.`, `1.e5`) is an error too. A
`string_to_float` failure is an error instead of `0.0`. `+nan` is accepted like `nan` and `-nan`.
Tests: "Number edge cases" group in `test/stdlib/test_toml.march`, passing interpreted and compiled.

## Follow-ups (2026-12-19)

- Leading zeros: `parse_number` returns `Err("leading zeros are not allowed")` when the integer
  part has more than one digit and starts with `0` (`007`, `00`, `+01`, `0_1`, `00.5`, `01e2`), as
  TOML 1.0 requires. `0`, `+0`, `-0`, `0.5` and exponent digits (`1e07`) are unaffected.
- `float_value`'s `None -> err(st, "invalid float")` arm could not be reached: `parse_number` only
  builds text in `string_to_float`'s grammar (the C, OCaml and JS versions share it, and an
  overflowing exponent gives `inf`, not `None`). `float_value` now returns the value itself, and the
  `None` arm panics as unreachable instead of posing as a parse error.

Tests: "leading zeros are an error" and "zero alone, signed zero and exponent leading zeros are
fine" in the "Number edge cases" group of `test/stdlib/test_toml.march`.
