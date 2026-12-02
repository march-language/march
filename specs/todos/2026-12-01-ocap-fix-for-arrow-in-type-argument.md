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
