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

## Fixed (2026-12-22)

Only `Desugar.desugar_module` expanded `derive`; the prompt calls `desugar_decl` on one
declaration, which leaves it alone, and the typechecker and evaluator then skip it. The
expansion of one declaration level (`expand_level`) is now a function of its own, and
`Desugar.desugar_prompt_decl` runs it on a prompt line against the declarations the session
accepted so far (typed or preloaded). A `derive` line becomes several impls, each checked,
evaluated and handed to the JIT like a typed `impl`. `satisfy` had the same gap and is fixed
with it, as are both inside a `mod` typed at the prompt. An unknown type or interface in
the line is now reported. The line REPL, the TUI and the browser REPL all use it.

A second bug hid behind the first, for impls on records in the JIT (hand-written ones too):
a record value is structural in the fragment that passes it, and `Mono` maps the shape back
to its named type with the module's own type list, which in a fragment lacks types from
earlier lines. `compare(x, y)` was an ambiguous interface call and `show(x)` printed the
structural form. `Mono.monomorphize` takes the session's types as `context_types`.

Tests: `test/test_jit.ml` "a derive typed at the prompt" (JIT and interpreter), and three
cases in `scripts/browser-repl-smoke.js`.

Found on the way and filed: `specs/todos/2026-12-22-jit-repl-redefined-type-stale-impl.md`,
`specs/todos/2026-12-22-jit-repl-newtype-int-in-container-prints-tagged.md`.
