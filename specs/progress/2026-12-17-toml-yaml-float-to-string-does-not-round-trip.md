# `[P2]` `Toml.to_string` and `Yaml.to_string` write floats that parse back to a different value (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

`Toml.to_string(TFloat(0.1 +. 0.2))` and `Yaml.to_string(YFloat(0.1 +. 0.2))` both give
`"0.3"`. Both docs promise that `parse` reads the output back to the same value. They use
`float_to_string` (about 12 significant digits); `Json` has a shortest-round-trip printer
(`Json.number_to_string`) that both could share.

## Fixed (2026-12-19)

`Toml.to_string` and `Yaml.to_string` write a float with a private `float_text` in each module
(`stdlib/toml.march`, `stdlib/yaml.march`). NaN and the infinities come first (TOML `nan`, `inf`,
`-inf`; YAML `.nan`, `.inf`, `-.inf`), then negative zero as `-0.0` (read from
`float_to_string`'s sign, since `==` cannot see it). Any other value is `json_number_string`,
the shortest decimal that reads back as exactly the same Float (the printer behind
`Json.number_to_string`), with `.0` appended when the text has neither `.` nor `e`, so a whole
float such as `2.0` does not read back as an Int. `0.1 +. 0.2` is now `0.30000000000000004`.

Tests: in `test/stdlib/test_toml.march`, exact text for `0.1 + 0.2`, `2.0`, `-0.0` and the
specials, and a `Check.all` property over the specials, `-0.0`, a few extremes and
`Gen.float(-1.0e9, 1.0e9)`: parsing `a = <text>` gives a `TFloat` with the same value (NaN
compared with `float_is_nan`) and the same text. The same pair in `test/stdlib/test_yaml.march`,
except the property covers finite values and `-0.0` only: on this branch `Yaml.parse` reads
`.inf`, `-.inf` and `.nan` as strings, until `coerce_scalar` learns them in the stdlib fuzz plan's
Task 2 (`specs/todos/2026-12-19-yaml-float-specials-roundtrip-test.md`). Passing interpreted
(`test_stdlib_march.exe test toml|yaml`) and compiled (`--compile --test`).
