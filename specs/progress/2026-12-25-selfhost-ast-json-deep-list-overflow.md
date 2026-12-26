# selfhost: the AST-to-JSON writer overflows the stack on a long list literal

Logged 2026-12-25.

`selfhost/lexdump.march parse` dies on a file with a list literal of about
60 elements or more:

```march
mod T do
  fn f() do
    [d_0(), d_1(), d_2(), ..., d_67()]
  end
end
```

```
march: fatal SIGSEGV ... fault in its stack guard page (overflow)
```

50 elements are fine, 68 are not (dev build, no `--opt`). The parser is not
the problem: `lexdump diag` reads the same file. A list literal is a nested
`Cons(x, Cons(y, ...))`, one level per element, and
`selfhost/ast_json.march` walks it with non-tail recursion through several
functions per level, on the runtime's 1 MiB task stack
(`MARCH_STACK_MAX`).

The OCaml writer has no such limit, so this is a difference between the two,
only one the corpus did not reach until `selfhost/parser_tables.march`. The
generator now joins its string pieces sixteen at a time to stay under it
(`selfhost/gen/gen_tables.ml`, `chunks`).

To do: find which function's frames are large (a `--opt 2` build may already
be enough), or write the list case of the writer as a loop. Then add a
500-element list literal to the hard cases of `selfhost/test/test_selfhost.ml`.

Update 2026-12-26: the same limit applies to the frontend program at the
seam, at a higher count: built with `--opt 2`, `selfhost/frontend.march`
reads a 1000-element list literal and overflows on 5000. So `--opt 2` moves
the limit and does not remove it. Item 1 of
`2026-12-26-selfhost-seam-open-items.md`.

## Done, 2026-12-26

Fixed in the runtime, not in the writer: `main` now has a 256 MiB stack
(`specs/progress/2026-12-26-main-stack-limit.md`). The `deep` inputs of
`selfhost/test/test_selfhost.ml` hold a 4000-element list literal, 3000
nested brackets and a 4000-term sum, and every group reads them: the JSON
writer, the diagnostics, the wire writer and the seam. The generator's
sixteen-at-a-time join (`selfhost/gen/gen_tables.ml`) is no longer needed
and was left as it is.
