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
