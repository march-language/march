`[P3]` Capture fixes for an arrow inside a type argument, and its parse (2026-12-01)

Two gaps found migrating `test/cap_conformance/capture_stored_in_record_list_vault.march` in ocap
phase 8c-2:

- `capture_into_pure` at a parameter like `fs : List(String -> String)` carries no machine fix
  (only help text): `Capture_fix` places edits at the end of a parameter's type and before
  ` do`, not inside a type argument. The hand migration was `fs : List(String -> String) needs c`
  (a nested bare position takes the set written above it). The fix could write that.
- `List(Int -> Int needs c)` does not parse: the parser reports the enclosing `mod` as having
  no matching `end`, far from the cause. `List((Int -> Int needs c))` parses. Either accept the
  unparenthesised form inside a type argument or report it where it is written.

**Done (2026-12-04).**

- A bound records `b_reach`: whether a capture variable written at the top of the parameter's
  type would bound it (`Capture.top_reaches`, over `covered_by_top`: the parameter's own set and
  every bare position the top set reaches, so not what an arrow is given). The parameter fix
  (`fix_params`, the `capture_into_pure` edit) keys on `b_reach` instead of `b_top`, so a bare
  arrow inside a type argument gets the same ` needs c` at the end of the parameter's type. The
  clause gains `c` when any set the variable covers flows into the function's value (the body
  calls a closure taken out of the list), not only the parameter's own set; a parameter counts
  for the fresh-variable ranking, and for `MARCH_CAPTURE_MIGRATE`, when the top variable would
  cover any set in it. Golden: `test/errors/capture_into_pure_2` (machine-applicable, verified
  by `bin/fix_verify.ml`).
- `ty_app`'s type arguments are `ty_needs` (no new menhir conflict: 7 before and after), so
  `List(Int -> Int needs c)` reads as `List((Int -> Int needs c))`. tree-sitter's
  `type_application` takes `_type_with_needs` (and `variant` spells its arguments the same way,
  which the existing `type_application`/`variant` conflict needs); corpus case "Capture set
  inside a type argument". Parse test in `test/test_compiler.ml`.
