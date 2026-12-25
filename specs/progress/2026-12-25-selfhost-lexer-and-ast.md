# The March lexer and AST types, written in March

Done 2026-12-25. A prototype: the first two pieces of the compiler frontend
as March libraries, next to the OCaml ones.

## What landed

- `selfhost/token.march` (`MarchToken`): one constructor per token the lexer
  makes, the keyword table, and each token's OCaml name.
- `selfhost/lexer.march` (`MarchLexer`): a port of `lib/lexer/lexer.mll`. A
  pure function from text and state to a token and the next state. Same
  tokens, payloads, positions and errors.
- `selfhost/ast.march` (`MarchAst`): every type of `lib/ast/ast.ml` as a
  March type, with the pure helpers (`show_ty`, `show_needs`,
  `proof_children`, `inspect_unprintable_ty`, the defaults).
- `selfhost/lexdump.march`: prints a file's tokens; the test runs it.
- `selfhost/test/test_selfhost.ml`: holds the March lexer equal to the OCaml
  one on 2279 repository files, a file of every keyword, 89 hard cases and
  3000 damaged copies; and `show_ty` equal on 240 generated types.
- CI: `@selfhost/runtest` runs in the `forge` shard; the `rest` shard's
  guard now knows the directory. `scripts/affected.sh` selects the test for
  `selfhost/*`, `lib/lexer/*`, `lib/parser/*` and `lib/ast/*`.

## What was learned

- The port found no difference from the OCaml lexer on the first run. The
  test was then broken on purpose twelve ways and failed each time.
- The repository's own sources do not reach three corners of the lexer
  (`\r` in a `"""` string, an atom followed by `'`, braces nested in an
  interpolation). Only the hand-written cases do.
- Speed is not a problem at this stage: 10.6 MB of source lexed and printed
  in about 1.6 s with `--opt 2`.
- Constructors are global, so `Linear`, `Permanent`, `OneForOne` and
  `LitInt` had to be renamed in the AST (the stdlib has them). Type
  declarations may refer to each other in any order, records included.
- `sig` is a keyword, a `doc` string may not precede a `type`, and `${` in a
  doc string starts an interpolation.

## Not done

The token filter, the parser, and an AST-to-JSON writer:
`specs/todos/2026-12-25-selfhost-token-filter-and-parser.md`.
