# Compiled Float division by zero panics instead of calling exit(1)

Fixed 2026-12-13, prompted by a downstream report that `1.0 / 0.0` panics
instead of returning infinity. That part is by design (core-march.md
δ-Div-0F; the interpreter, native code and JS all stop) and is unchanged.

But the compiled helper, `march_checked_fdiv`, printed
`march: runtime error: division by zero` and called `exit(1)` rather than
panicking. So a Float division by zero inside a `--compile --test` binary ended
the whole run at that test, and inside an actor skipped supervision. It now
calls `march_panic_owned("division by zero")`, exactly as `Int` division
(`march_checked_div_op`) does, and is reported as the same `[runtime_error]`.

Tests: `test/test_codegen.ml` "compiled Float division by zero panics one test,
not the runner" (2 tests, 1 failure; before, the runner exited at the first);
the existing #1169 test now expects the panic's "run-time error" wording.
