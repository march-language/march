# selfhost: the token filter and the parser in March

Logged 2026-12-25.

`selfhost/` has the March lexer and the AST types
(`specs/progress/2026-12-25-selfhost-lexer-and-ast.md`). The next pieces, in
order:

1. **An AST-to-JSON writer in March**, equal to `lib/dump/ast_json.ml`
   (1142 lines). This is the oracle for the parser: both parsers dump, the
   test diffs. Until it exists most of `MarchAst`'s node types are
   typechecked but never built.
2. **The token filter** (`lib/parser/token_filter.ml`, 943 lines): newline
   handling inside `match` bodies, the contextual keywords (`test`,
   `describe`, `setup`, `may`, `or`, `role`), and the tokens only it makes
   (`MODULE_KW`, `ELIF`, `SCOPED`, `INIT_PAREN`, `LPAREN_STMT`, `CALC`,
   `REVEAL`, `FORALL`, `EXISTS`, `GHOST`, `ENSURES`), which `MarchToken`
   does not have yet. It can be held equal on its own: dump the filtered
   token stream on both sides, as the lexer test does.
3. **The parser** (`lib/parser/parser.mly`, 2833 lines; `parse.ml`, 523).
   The grammar is LR and menhir reports 7 shift/reduce conflicts resolved
   arbitrarily; a March parser is recursive descent, so precedence and those
   seven resolutions must be reproduced by hand. Aim for the same AST and
   the same accept/reject verdict first, and the same error text later.

Open questions:

- A float token keeps its source text. The parser must turn it into the
  Float `float_of_string` gives; `string_to_float` is C `strtod`. Check they
  agree on every float literal in the corpus (the JSON dump will show it).
- The test's corpus leaves out `test/two_node`, `test/cap_conformance` and
  the other `test/` directories only to keep the dune dependencies short.
  A by-hand run over every `.march` file in the repository (3091, with
  `MARCH_TEST_CORPUS=.`) was equal.

This unblocks `forge audit` moving to March
(`2026-12-24-forge-audit-needs-march-parser.md`,
`2026-12-25-forge-audit-collect-in-march.md`).
