# `[P3]` tree-sitter: prefix `not` (`not Mod.f(x)`) is not an operator (2026-12-19)

The compiler reads `not <operand>` as `!<operand>`: `lib/parser/token_filter.ml` promotes
`LOWER_IDENT "not"` to `BANG` when an operand follows (see
`specs/progress/2026-10-29-not-at-block-start-parses-as-two-statements.md`), so
`let a = not M.g(x)` and `if not M.g(x) do 1 else 2 end` compile and run.

`tree-sitter-march/grammar.js` has no such rule; `not` is a plain identifier. Checked with
tree-sitter CLI 0.27.3 on the current grammar:

| source | tree |
|---|---|
| `if not Mod.g(x) do 1 else 2 end` | `ERROR` at `not` |
| `if not g(x) do 1 else 2 end` | `ERROR` at `not` |
| `let y = not Mod.g(x)` | no error, but two statements: `let y = not`, then `Mod.g(x)` |
| `not x` at block start | no error, two statements: `not`, then `x` |

Reported against `not Mod.f(x)`; the gap is any prefix `not`. The silent cases are worse
than the `ERROR` ones for highlighting and for tools that read the tree.

## Fix

Add `not` as a prefix operator in `unary_expression`, with the token filter's condition: an
operand (name, literal, `!`, upper name) directly after it. `not(` / `not,` / `not)` / `not`
at a line end stay an identifier, since `not` is also an ordinary function name. Add corpus
cases for each row above and `not` to `keyword-allowlist.txt` if the check needs it.
