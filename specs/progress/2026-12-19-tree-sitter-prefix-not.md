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

## Fixed (2026-12-22)

The operator is an external token, `_prefix_not` (`tree-sitter-march/src/scanner.c`): a
tree-sitter lexer rule cannot look past the token it matches, and the test needs the next
one. The scanner claims `not` when a name, a literal, an atom or `!` follows on the same
line, except a keyword that can follow a whole expression (`match not do`). Everything else
stays an identifier. In the tree it is a `unary_expression` whose operator is the anonymous
node `not`, which `tree-sitter-march/queries/highlights.scm` colours as an operator. The
Zed query (`zed-march/languages/march/highlights.scm`) does not name it yet: the extension
pins an older grammar revision, where the node does not exist and the whole query would fail
to load. Add it there with the next `rev` bump. `not` is not a lexer keyword, so `keyword-allowlist.txt` is unchanged.

Tests: two corpus cases in `tree-sitter-march/test/corpus/grammar_sync.txt`, one for the
operator (each row above) and one for `not` as a name. `scripts/check-tree-sitter.sh`
passes with tree-sitter CLI 0.26.7, the version CI pins.
