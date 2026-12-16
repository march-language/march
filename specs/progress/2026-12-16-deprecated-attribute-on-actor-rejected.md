# `@[deprecated]` on an actor is a parse error, not a silent no-op

Split from `specs/todos/2026-11-11-deprecated-attribute-on-types-and-modules.md` (which stays
open for types and modules).

`@[deprecated("...")] actor A do ... end` parsed, and the actor attribute rules in
`lib/parser/parser.mly` kept only `compat`, `remote` and `stdlib_internal`, so the attribute was
dropped and no use of the actor ever warned. Both actor rules (with and without `@invariant`)
now raise the same parse error a `type` or a `mod` gets, with the hint naming an actor.
Rejecting was chosen over supporting it because the attribute has no place in `DActor` and no
definition of a "use" of an actor yet; that design is the open todo.

Test: `test/errors/parse_error_23.march` (accepted with exit 0 before the fix). No grammar
change for tree-sitter: the rule only rejects.
