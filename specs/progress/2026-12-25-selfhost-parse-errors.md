# selfhost: parse error text and positions in March

Logged 2026-12-25.

`selfhost/parser.march` gives the same tree as the OCaml parser and the
same accept or reject verdict
(`specs/progress/2026-12-25-selfhost-parser.md`). For a rejected program it
gives only `ParseReject(line, col)`: the token where the recursive-descent
parser gave up. What is missing before a March tool can show a user a parse
error:

- **The position.** Menhir stops at the first token no LR item can shift.
  The March parser often stops later or earlier, because it commits to a
  rule by its first tokens. The test compares only the verdict.
- **The text.** `lib/parser/parse.ml` (523 lines) turns a menhir error into
  a diagnostic, and the grammar has `error` productions whose only job is a
  good message ("March `if` expressions always need an `else` branch").
  None of this is ported.
- **`Token_filter.make_with_state`**, which tracks open constructs for
  "missing `end`" messages.
- **The REPL entry points** (`repl_input`, `repl_sequence`, `expr_eof`,
  `ty_eof`).

The oracle exists: `test/errors/` pins the rendered text of every parse
error the compiler prints.
