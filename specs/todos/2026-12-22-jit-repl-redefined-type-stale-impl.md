# `[P3]` JIT REPL: re-declaring a type and its impl can keep calling the first impl (2026-12-22)

Found while fixing `specs/progress/2026-12-21-repl-toplevel-derive-ignored.md`. It does not
need `derive`:

    march(1)> type B = B(Int, Int)
    march(2)> derive Ord for B
    march(3)> compare(B(1, 2), B(1, 3))
    = -1
    march(4)> type B = B2(String)
    march(5)> impl Ord(B) do fn compare(a, b) do match (a, b) do (B2(_x), B2(_y)) -> 77 end end end
    march(6)> compare(B2("a"), B2("b"))
    runtime error: panic: non-exhaustive pattern match

The interpreter REPL (`MARCH_REPL_INTERP=1`) answers from the new impl. Without line 3 the
JIT does too, and `Show` re-declared the same way worked, so what decides it is which
fragment first compiled `Ord$B.compare` (or a wrapper around it): a later impl of the same
name is probably taken for already compiled (`Repl_jit.partition_fns`). Not traced.

Line 5 also warns "Non-exhaustive pattern match, missing case: (B(0, 0), B2(""))": the
typechecker still counts the first declaration's constructors as `B`'s. That part shows in
both modes.

Done when the session above prints `= 77` in the JIT with no warning, with a test in
`test/test_jit.ml`.
