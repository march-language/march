# `[P1]` Compiled `Base64.decode` accepts invalid input (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

Compiled, `Base64.decode("A")` is `Ok(Bytes(""))`, and `"ABCDE"`, `"AB=C"`, `"=AAA"`,
`"AAAA===="`, `"AA==AAAA"` and unpadded `"AB"` are all `Ok(..)`. The interpreter returns
`Err(:invalid)` for each, which is what the doc says ("wrong length, bad characters, or bad
padding"). Compiled only.

Cause: `march_base64_decode` (`runtime/march_extras.c`) never checks the length mod 4, stops
at the first `=` and ignores what follows it.
