# `[P1]` Compiled `Base64.decode` accepts invalid input (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

Compiled, `Base64.decode("A")` is `Ok(Bytes(""))`, and `"ABCDE"`, `"AB=C"`, `"=AAA"`,
`"AAAA===="`, `"AA==AAAA"` and unpadded `"AB"` are all `Ok(..)`. The interpreter returns
`Err(:invalid)` for each, which is what the doc says ("wrong length, bad characters, or bad
padding"). Compiled only.

Cause: `march_base64_decode` (`runtime/march_extras.c`) never checks the length mod 4, stops
at the first `=` and ignores what follows it.

## Resolution (2026-12-19)

`march_base64_decode` (`runtime/march_extras.c`) is now as strict as the
interpreter's `base64_decode` (`lib/eval/eval_net.ml`): a length that is not a
multiple of 4 is `Err("base64_decode: input length N is not a multiple of 4")`,
three or more trailing `=` are `Err("base64_decode: too much padding (more than 2
'=' characters)")`, and any other byte outside the alphabet, `=` before the last
two bytes and whitespace included, is `Err("base64_decode: invalid character")`.
The stale comment that said whitespace was ignored is gone. `Base64.url_decode`
still pads its input first, so unpadded URL-safe input keeps working, and a
length of 1 mod 4 is an error there too. The JS target has no `base64_decode`.

Pinned by `test/native/base64_decode_strict.march` (compiled and interpreted),
including length-4 inputs with whitespace (`"AB\nC"`, `"AB=\n"`, `"\tAB="`).
