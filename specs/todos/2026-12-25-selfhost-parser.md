# selfhost: the parser in March

Logged 2026-12-25.

`selfhost/` has the March lexer, the token filter, the AST types and the
AST-to-JSON writer (`specs/progress/2026-12-25-selfhost-lexer-and-ast.md`,
`2026-12-25-selfhost-token-filter.md`, `2026-12-25-selfhost-ast-json.md`).
So a March parser has its input (the filtered tokens) and its oracle (both
parsers dump JSON, the test compares). What is left:

- **The parser** (`lib/parser/parser.mly`, 2833 lines; `parse.ml`, 523).
  The grammar is LR and menhir reports 7 shift/reduce conflicts resolved
  arbitrarily; a March parser is recursive descent, so precedence and those
  seven resolutions must be reproduced by hand. Aim for the same AST and
  the same accept/reject verdict first, and the same error text later.
  `Token_filter.make_with_state` (open-construct tracking for "missing
  `end`" messages) is not ported and goes with the error text.

Open questions:

- The JSON writers skip some fields (`fn_needs`, `fn_attr_args`,
  `fc_params_span`, `ah_ensures`, `actor_mailbox`, `actor_remote`,
  `actor_migrate`, `actor_internal`, `iface_laws`, `md_needs`, the scopes of
  `TyNeeds`, protocol step spans). A March parser that gets one of them
  wrong would still dump equal. Either add them to both writers or compare
  them some other way.
- The filter port keeps two OCaml bugs
  (`2026-12-25-token-filter-requeue-reorders-tokens.md`,
  `2026-12-25-token-filter-lookahead-corrupts-positions.md`). Fixing them
  first makes the parser port simpler: positions become each token's own.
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
