# `[P3]` `String.repeat("", huge)` hangs; interpreter `int_pow` is linear in the exponent (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

- `String.repeat("", 100000000000000)` does not return in either mode (the loop runs `n`
  times for an empty string; `runtime/march_runtime.c` and `lib/eval/eval_builtins.ml`).
- `int_pow(1, 100000000000)` hangs the interpreter (linear loop in `eval_builtins.ml`) and is
  instant compiled (square-and-multiply).
- `string_repeat("abcd", 2^60)` exits with "string too large" compiled; the interpreter has
  no size check and did not finish in 20 s.

## Resolution (2026-12-19)

- `string_repeat` returns `""` at once when the string is empty or `n <= 0`:
  the interpreter, `march_string_repeat` (native) and the JS runtime (which
  threw a `RangeError` for a negative count). wasm already did. The
  interpreter now reports `string too large (repeat overflow)` when
  `len * n` exceeds `Sys.max_string_length`, the native message, instead of
  trying to allocate it.
- The interpreter's `int_pow` squares and multiplies with `int_wrapping_mul`,
  so it is logarithmic in the exponent and gives the same wrapping results as
  before and as native (`int_pow(3, 50)` is `-3174796738886245431` in both).
  The JS `march_int_pow` used `exp & 1` and `exp >>= 1`, which truncate the
  exponent to 32 bits; it now halves with `Math.floor(exp / 2)`.

Pinned by `test/native/string_builtin_parity.march` (all three backends) and
the `int_pow` rows of `test/native/string_builtin_bytes.march` (compiled and
interpreted: results past 2^53).
