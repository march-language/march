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
  threw a `RangeError` for a negative count). wasm already did.
- Too large a result is reported the same way on both backends. A total over
  2^57 - 9 bytes (OCaml's `Sys.max_string_length` on a 64-bit host; native
  checks the same bound, as well as `len * n` overflowing) is `string too
  large (repeat overflow)`. A smaller total that cannot be allocated is `out
  of memory`: native exits through `march_string_alloc`, and the interpreter
  catches OCaml's `Out_of_memory` (it used to die with an uncaught exception
  and a backtrace, e.g. `String.repeat("abcd", 2^50)`). Native used to say
  `out of memory` for `("ab", 2^62 - 1)`, whose total fits an int64; it now
  says `string too large`, as the interpreter does. `String.repeat` and
  `string_repeat` share one interpreter helper (`repeat_string`).
- The interpreter's `int_pow` squares and multiplies with `int_wrapping_mul`,
  so it is logarithmic in the exponent and gives the same wrapping results as
  before and as native (`int_pow(3, 50)` is `-3174796738886245431` in both).
- The JS `march_int_pow` follows the target's Int convention: an argument or
  result outside ±(2^53 - 1) throws a `RangeError` (`__int_check` /
  `__int_result`), the exponent's bits are read through BigInt (it used
  `exp & 1` and `exp >>= 1`, which truncate to 32 bits, and returned floats
  such as `7.178979876918526e+23` or `Infinity`), and a negative exponent
  panics `int_pow: negative exponent` as native and interpreted do (it
  returned 0).

Pinned by `test/native/string_builtin_parity.march` (all three backends,
including `int_pow` up to 2^53 and the negative-exponent panic) and
`test/native/builtin_wide_limits.march` (compiled and interpreted: `int_pow`
results past 2^53, and five `String.repeat` counts on either side of the
limit, each run by the `_repeat` rules).
