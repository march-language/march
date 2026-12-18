# `[P3]` `String.repeat("", huge)` hangs; interpreter `int_pow` is linear in the exponent (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

- `String.repeat("", 100000000000000)` does not return in either mode (the loop runs `n`
  times for an empty string; `runtime/march_runtime.c` and `lib/eval/eval_builtins.ml`).
- `int_pow(1, 100000000000)` hangs the interpreter (linear loop in `eval_builtins.ml`) and is
  instant compiled (square-and-multiply).
- `string_repeat("abcd", 2^60)` exits with "string too large" compiled; the interpreter has
  no size check and did not finish in 20 s.
