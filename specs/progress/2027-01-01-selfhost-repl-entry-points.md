# selfhost: the parser's other entry points

2027-01-01. `repl_input`, `repl_sequence`, `expr_eof` and `ty_eof`, the entry points the
REPL, `forge search` and schema migration use, now exist in March and cross the seam
(`MARCH_FRONTEND`), as a program and as a library.

- **Parser.** `MarchParser.repl_item` decides between a declaration and an expression. Three
  tokens start both: `fn` (a function if a name and then `(` or `[` follow, else a lambda),
  `tag` (a declaration if a tag's name follows) and `let` (`let?` and `let*` are their own
  forms).
- **Diagnostics.** `MarchParse.entry` runs the same code as `module_`; the automaton starts
  from the entry point's own state. The caller's `stuck` text is still put in by the OCaml
  side, for every entry point.
- **Wire.** `lib/wire/gen/gen_wire.ml` has a list of roots and writes a reader and a writer
  for each. A frontend is now called with the entry point's name first:
  `frontend ENTRY NAME PATH`, `answer(entry, name, src)`.
- `Parse.ty` is new, the text form of `Parse.ty_of_lexbuf`.

**Test.** `selfhost/test/test_inproc.ml`, "the other entry points": 120 texts written by hand
and 12000 pieces cut from the corpus (the text under a span of the tree, two or three of
those in a row, a run of tokens, a type after a `:`, and damaged copies of each), all compared
at all four entry points, tree or diagnostic. It also fails if too few are accepted. With
`MARCH_TEST_PIECES=200000`: none differ; 87452 are expressions, 100585 REPL inputs, 150301
sequences and 62699 types. `test_selfhost.ml` crosses each one through the program, in both
forms.

**Found on the way.** A float literal too large for a Float (`2.0e400`) made two things fail.
The text writer sent it as JSON's `"Infinity"`, which the reader refuses; and the March
formatter never finished on it, so `forge format` hung. The damaged copies change when the
corpus does, and one had made such a literal. Both have cases of their own now.
