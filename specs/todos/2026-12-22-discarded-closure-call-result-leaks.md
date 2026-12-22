# `[P2]` A closure call used as a statement leaks its result (compiled) (2026-12-22)

```march
fn each(k : Int, f : Int -> String) : () do
  if k == 0 do () else
    f(k)
    each(k - 1, f)
  end
end
```

`each(100, fn i -> "v" ++ int_to_string(i))` leaves 100 cells live, at `--opt 0` and at the default
level. `let _ = f(k)` does not leak, and neither does a statement that calls a known function. Any
callback whose result is thrown away is affected. `HttpTransport`'s streaming loops leaked one String
per chunk this way (`specs/progress/2026-12-22-http-stream-request-compiled-panics.md`; they use
`let _ =` now).

Likely cause: `Perceus_core.discarded_call_result_ty` (`lib/tir/perceus_core.ml`), which decides what
a discarded statement must drop, matches `EApp` and an `ECase` whose arms end in one, but not
`ECallPtr`, and `tir_expr_ty` has no `ECallPtr` case to type it by. Check first that a closure call
always returns an owned value, as the `let _ =` path already assumes. Then look for other `f(x)`
statements in stdlib that would now be released, and run the IR oracle: this changes the IR of every
program with such a statement.
