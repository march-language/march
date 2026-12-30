# selfhost: the parser's REPL entry points

Logged 2026-12-25.

`selfhost/parser.march` and `selfhost/parse.march` port one entry point of
`lib/parser/parser.mly`: `module_`. The other four are not ported:
`repl_input`, `repl_sequence`, `expr_eof` and `ty_eof`.

What a port needs:

- **Trees.** `MarchParser` has the functions for expressions, types and
  declarations already; each entry point is a short function over them. The
  REPL-only grammar rules are few (a bare `name = expr` binding is one, and
  its action raises a message of its own).
- **Diagnostics.** `selfhost/parser_tables.march` already carries the start
  state of every entry point (`start_repl_input()`, ...), so `recognize` in
  `parse.march` only needs the start state as a parameter. `Parse.run` takes
  a `stuck` text that the REPL sets; port that parameter too.
- **The test.** `selfhost/test/test_selfhost.ml` compares `module_` only.
  Add inputs for each entry point: expressions and types cut out of the
  corpus, and damaged copies of them.

No March tool needs these yet. A REPL or an `eval` command written in March
would.
