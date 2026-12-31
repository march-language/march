# selfhost: the parser in March

Logged 2026-12-25. Done 2026-12-25.

`selfhost/parser.march` (`MarchParser`) is a recursive-descent port of the
LR grammar in `lib/parser/parser.mly`. `MarchParser.module_(file, src)`
runs the March lexer and token filter and gives the `MarchAst` module the
OCaml parser gives, or `Err` for a program the OCaml parser rejects.
Nothing in the compiler runs it; it is a library for March tools.

## How it is held equal

`selfhost/test/test_selfhost.ml`, group `parser`. Both parsers print the
tree as JSON (`Ast_json.module_to_json` with an empty type table,
`MarchAstJson.module_`) or `ERROR`, and the test compares the text:

- the 2282 corpus files (2221 accepted, 61 rejected by both);
- 3000 damaged copies of small corpus files (same verdict on each);
- the lexer and filter cases;
- about 110 cases written by hand, for the corners the corpus uses rarely
  or never. About half are programs both parsers must reject.

A run by hand over every `.march` file in the repository
(`MARCH_TEST_CORPUS=.`, 3095 files) was equal too.

Twelve deliberate breaks of the March parser each turned the test red. One
(a wrong default for a `backoff` label that is left out) was green at
first, and a case was added for it.

## What the first run found

The port typechecked and then matched on 2278 of 2282 corpus files at the
first comparison. The four that differed had one cause: a `let` in a lambda
body spans to the end of the last `let` of that body, not to its own end,
because the grammar rule is right-recursive and `$loc` covers the rest.

## What is not done

- The text of parse errors, and the position menhir reports. A rejected
  program gets `ParseReject(line, col)` where this parser gave up
  (done since: `specs/progress/2026-12-25-selfhost-parse-errors.md`).
- The REPL entry points (`repl_input`, `repl_sequence`, `expr_eof`,
  `ty_eof`).
- Fields the JSON writers skip are not compared
  (`specs/progress/2026-12-25-ast-json-skips-fields.md`: since compared, in the wire format).
- Float literals go through `string_to_float` (C `strtod`) where OCaml uses
  `float_of_string`. Every float literal in the repository gives the same
  JSON on both sides; nothing proves it for all literals.

This unblocks `forge audit` moving to March
(`specs/todos/2026-12-24-forge-audit-needs-march-parser.md`,
`specs/todos/2026-12-25-forge-audit-collect-in-march.md`).
