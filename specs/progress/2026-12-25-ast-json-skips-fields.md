# The AST JSON writers skip fields, so the March parser is unchecked there

Logged 2026-12-25.

`lib/dump/ast_json.ml` (what `--emit-core-ast` prints) leaves some fields
of the tree out, and `selfhost/ast_json.march` mirrors it. The March parser
is held equal to the OCaml parser by comparing that JSON
(`specs/progress/2026-12-25-selfhost-parser.md`), so these fields are built
by `selfhost/parser.march` but compared by nothing:

`fn_needs`, `fn_attr_args`, `fc_params_span`, `ah_ensures`,
`actor_mailbox`, `actor_remote`, `actor_migrate`, `actor_internal`,
`iface_laws`, `md_needs`, the scopes of `TyNeeds`, and the spans of
protocol steps.

Where one of them decides the verdict (a duplicate `mailbox` clause, two
clauses with different `needs`), the hand-written cases do cover it. The
value itself is not covered.

Options: add the fields to both writers (this changes `--emit-core-ast`
output, so the types oracle baseline and any consumer move with it), or
give the test its own writer pair that prints every field.

## Done, 2026-12-26

The second option, in a stronger form. The test got a writer pair that
prints every field, and it is the format the tree crosses the seam in
(`lib/wire`, `selfhost/ast_wire.march`), generated from the types of
`lib/ast/ast.ml` so it cannot leave a field out. The `wire` group of
`selfhost/test/test_selfhost.ml` compares the two parsers in it.

The two parsers agreed on every one of these fields, on the corpus (2284
files), 3000 damaged copies and the hand-written cases: the comparison found
no difference. Setting `fn_needs`, `actor_mailbox` or `iface_laws` to nothing
in `selfhost/parser.march` turns the group red.

`--emit-core-ast` is unchanged and still leaves those fields out.
