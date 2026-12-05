# Formatter keeps every comment; `forge format` no longer runs the `march` on PATH (2026-12-05)

Reported as "the forge format tool breaks forgepm and destroys many files". Reproduced on a copy
of `~/code/forgepm` (155 `.march` files).

## What went wrong

1. **`forge format` ran the first `march` on PATH** (`forge/lib/cmd_format.ml` built a
   `march fmt …` command line). On the reporting machine that was a v0.5.0 install, older
   than the #1174/#1175 round-trip check, so it wrote whatever the formatter produced: an
   unparseable `lib/forgepm/web/pages.march` among 142 rewritten files. `forge format --stdin`
   already formatted in-process; only the file mode shelled out.
2. **Comments were dropped** (current formatter too). `format_module` only flushed comments
   before a declaration, so a comment inside a function body was moved out of the function to
   the next declaration's head, and one after the last declaration (or after the module) was
   lost. `lib/forgepm/migrations.march` kept 3 of its 178 comment lines; `application.march`
   lost the NOTE block in `start()`. The round-trip check could not see it: comments are not
   in the AST.
3. **`~H"""${a}${b}"""` printed as `~H(… ++ …)`**, which does not parse. `try_collect_interp`
   expected a string segment after every `to_string(e)`, but `desugar_interp` emits none
   between two adjacent interpolations, so the chain was not recognised as interpolation and
   the sigil fell back to a parenthesised operand.
4. **Hand-wrapped code was flattened**: a call, a `++` chain or a `match` subject written
   across lines came back on one line (forgepm's SQL `++` chains: hundreds of columns), and
   blank lines between statements were deleted.

## What changed

- `forge format` formats in-process with `March_format.Format.format_source_checked`
  (`Cmd_format.format_files`), writes through a temp file and a rename, and leaves a file it
  cannot format exactly as it was.
- `lib/format/format.ml`:
  - `scan_source` records, per line, whether it starts inside a literal or block comment and
    whether it holds code or a comment.
  - `emit_decls`: a declaration with a comment between its first line (its doc string or
    attribute included) and its last (`decl_end_line`: the furthest span in it, since a
    multi-clause `fn` carries only its first clause's span) is copied from the source,
    re-indented (`emit_verbatim`; lines inside a multi-line literal are left untouched).
    Nested modules are still printed declaration by declaration.
  - Comments above `mod`, after the last declaration (top level and nested `mod`), and after
    the module are kept in place; a blank line around a comment is kept.
  - `emit_body` keeps a blank line between two statements.
  - `try_collect_interp` accepts adjacent interpolations.
  - `emit_wide` / `wide_text`: a call too wide for 80 columns breaks one argument per line, a
    `++` chain one operand per line, also for a `match` subject and the leading arguments of
    a call ending in a multi-line lambda. A nested record field's width now counts the field
    name (an 83-column line was let through).
  - `verify_format` also refuses output whose comments differ (missing or reordered) from the
    input's.
- Tests: `test/test_fmt.ml` group `lossless` (6 cases, each failing on the old formatter);
  `forge/test/test_forge.ml` group `format` (a destructive `march` shim on PATH changes
  nothing; `format_text` outcomes).

## Verification

- forgepm copy: 142 files formatted, 0 refused, every comment kept, a second run changes
  nothing, `forge check` and `forge build` clean, `forge test` identical to the unformatted
  baseline (479 passing, then the same pre-existing exit 255 in both).
- Sweep over every `.march` file in this repository (1895): 0 refusals for comments, 66 AST or
  parse refusals, a strict subset of the 71 the old formatter had (open:
  `specs/todos/2026-12-05-formatter-remaining-round-trip-refusals.md`).
