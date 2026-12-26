# Checked Datalog rules: `~dl"..."` literals and `derive Relation`

**Logged:** 2026-12-25. **Status:** done.

## What it is

- `~dl"..."` is a Datalog program as a literal. The compiler checks it; at
  run time it is `Datalog.of_string_exn(text)`.
- `derive Relation for T` makes a record type a relation. It writes one
  function, `<snake>_relation() : Datalog.DlRelation(T)`.
- `Datalog.encode`, `encode_all`, `rows`, `holds`, `decode_fact` and
  `relation_name` work through that value.

User documentation: `docs/datalog.md`, `specs/lang/errors/dl_rule.md`,
`specs/lang/interfaces.md` ("derive Relation"), `specs/lang/surface-syntax.md`
("Sigils").

## Where the code is

| Piece | File |
|---|---|
| The check (parser, static stage, schema check) | `lib/dlcheck/dl_check.ml` |
| The hook: schema from the environment, spans | `lib/typecheck/typecheck.ml`, `check_dl_literal` |
| `derive Relation` | `lib/desugar/desugar_derive.ml` |
| `DlRelation` and its functions, `of_string_exn` | `stdlib/datalog.march` |
| `~dl` to `Datalog.of_string_exn` | `lib/desugar/desugar.ml`, the `ESigil` arm |
| Tests | `test/test_dl_check.ml`, `test/errors/dl_rule_*`, `test/stdlib/test_datalog.march` ("typed relations") |

## Decisions

- **No lexer or parser change.** `~name"..."` already lexes, and the
  desugarer turns it into a call. The typechecker checks the call
  `Datalog.of_string_exn(<string literal>)`, so a direct call is checked
  too, and tree-sitter is untouched.
- **`~dl` does not go through `Sigil`.** Every other sigil is
  `Sigil.name(text)`. A `Sigil.dl` that called `Datalog` passed every test,
  but it raised the count CI caps in the `refinecheck` job (skipped
  obligations in a check of `stdlib/list.march`) from 79 to 96, over the
  ceiling of 84. No proof got weaker: with `List` as the entry file, 17
  value laws are proved again instead of taken from the manifest, and there
  they cannot be (`unbound variable: List.find`). Why a call from `Sigil`
  into `Datalog` moves them is not known; it is filed as
  `specs/todos/2026-12-25-lemma-digest-entry-file-reach.md`. Sending `~dl`
  straight to `Datalog.of_string_exn` leaves the count at 79.
- **The check is OCaml, the engine is March.** The compiler cannot run March
  code while it compiles (the interpreter needs the whole stdlib loaded and
  takes seconds). So `Dl_check` repeats the engine's static stage: the same
  tokens, grammar and order of checks. `test_dl_check`'s parity case holds
  `Dl_check.engine_error` equal, word for word, to `Datalog.error_to_string`
  of `Datalog.of_string` on about 400 texts, generated and hand-picked. A change to either
  side that the other lacks fails that test. When the compiler can evaluate
  March at compile time, the OCaml copy of the static stage can go; the schema
  check stays.
- **A relation is found by its function.** `edge` is in scope when
  `edge_relation` is, with result type `DlRelation(_)`. That follows `import`
  with no new scoping rule.
- **Records are structural**, so the function's type is
  `DlRelation({ from : String, to : String })` and has lost the written field
  order. The hook finds the declaration again in `env.records`: a record whose
  name gives this relation name and whose field set matches.
- **No return-type dispatch.** `from_json` picks a decoder by result type and
  is special-cased in four compiler stages. A relation value passed as an
  argument needs none of that.
- **Kinds are unified over the whole literal.** A column of a relation the
  literal defines for itself has one kind in every rule; a variable has one
  kind in its rule. A clash names both places.
- **Only names that are read are checked.** A misspelt head defines a new
  relation. Declared relations are checked wherever they stand.

## Verification

- Parity, positions and schema cases: `test/test_dl_check.ml` (compiler suite,
  groups `dl_check` and `dl_relation`).
- 27 deliberate breaks of `dl_check.ml`: each fails the `dl_check` group. Four
  were not caught at first (a negative factor on the left of `*`, the label of
  a fact, the order of the width and safety checks, variables shared across
  rules); each now has a case. The parity case then found a real difference
  the breaks had not: the engine checks every rule's widths before any rule's
  variables, and the check went rule by rule.
- The compiler's wording differs from the engine's on purpose (a sentence,
  no rule label, a note). `Dl_check.engine_error` keeps the engine's words
  for the parity case.
- End to end, interpreted and compiled, same output: the `dl_relation` group.
- Rendered diagnostics: `test/errors/dl_rule_1` to `dl_rule_8`,
  `unknown_derive_3`, `unknown_derive_4`, `sigil_interpolation_1`.
- A relation imported from another module (`MARCH_LIB_PATH`) was checked by
  hand, accepted and refused. It has no test.
- Unchanged: `stdlib/lemmas.verified` apart from the digests of the lemmas in
  `datalog.march`; the refinement audit baseline; the skipped-obligation
  count CI caps (79).

## Limits

- Columns are `String` or `Int`.
- A literal is parsed and compiled each time it is evaluated.
- Two literals are two programs.
- The explain page's program and the golden corpus cover the caret inside a
  one-line and a triple-quoted literal. A literal with a `\"` escape gets the
  whole literal as its span, with the line and column in a note.
