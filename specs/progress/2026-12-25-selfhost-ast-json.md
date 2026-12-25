# selfhost: the AST-to-JSON writer in March

Done 2026-12-25.

`selfhost/ast_json.march` (`MarchAstJson`) is a port of
`lib/dump/ast_json.ml`: `module_`, `decl`, `expr`, `pattern`, `ty`, `fn_def`
give the JSON `--emit-core-ast` prints for the same tree, byte for byte.
`"resolved_ty"` is always `null`, as from the OCaml writer with an empty
type table (there is no typechecker in March).

It is the oracle for a March parser: both parsers dump, the test compares.

Floats: the OCaml writer uses `%.17g`, which March does not have.
`MarchAstJson.float` gets the double's exact decimal digits through `BigInt`
and rounds half to even. Checked against C on 328 doubles by hand, and in
the test on 38, with exact ties among them. Negative zero prints `0`, not
`-0`.

Held equal by `selfhost/test/test_selfhost.ml`, case `the AST as JSON`: 64
trees (about 2 MB of JSON), which are corpus files chosen to reach every
JSON key and node kind, plus one tree built by hand for what the parser
never makes. The case fails if a node kind is in no tree. The test prints
each OCaml tree as a March program that builds it, so every node type of
`MarchAst` is now built and read, which the lexer-and-AST step left open.

Fourteen deliberate breaks of the writer each turned the test red; one
(rounding a tie half up) needed a tie float added first.

What the writers do not print is listed in
`specs/todos/2026-12-25-selfhost-parser.md`.
