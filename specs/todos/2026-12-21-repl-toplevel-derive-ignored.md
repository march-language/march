# `[P3]` A `derive` typed at the REPL prompt is ignored (2026-12-21)

Found while checking the `derive Ord` payload fix (specs/progress/2026-12-21-derive-ord-ignores-payloads.md).

Typed one line at a time into `march` (the REPL), a type and its `derive` line are accepted,
but the derived impls never exist:

```
march(1)> type B = B(Int, Int)
march(2)> derive Eq, Ord for B
march(3)> compare(B(2, 6), B(1, 5))
-- INTERFACE --------------------------------------------

`B` does not implement interface `Ord`. [missing_impl]
The call to `compare` needs it here.
```

The same happens for `derive Show` (`show(B(1, 2))`) and `derive Hash` (`hash(B(1, 2))`).
Reproduced on main at 010c57550 (after #1602). Loading the same declarations from a file with
`:load` works, so the gap is in how the REPL handles a top-level `derive` declaration on its
own line (likely the derive expansion in `lib/desugar/desugar_derive.ml` runs per module, and
the REPL's incremental path does not run it, or runs it without the earlier `type` in scope).

Done when a `derive` line typed at the prompt makes the impls available to later lines, for
every derivable interface, with a test in the REPL/JIT suite (`test/test_jit.ml`).
