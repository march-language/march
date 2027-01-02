# Drop code reads some record fields by name at run time

Found 2026-12-31 while profiling the March parser (`selfhost/parser.march` on
itself, `--opt 2`, callgrind).

`__drop$AstName`, `__drop$AstSpan`, `__drop$AstFnDef` and others call
`march_record_field_dyn` for fields of records whose types are declared
(`selfhost/ast.march`). The call finds the field by its name in the record's
shape: about 100 instructions where a load is one. It was called 49,000 times
in one parse, about 4% of all instructions.

`emit_field` in `lib/tir/llvm_emit_data.ml` makes that call when
`get_record_fields` finds no fields for the object's type, or the field's type
is a type variable. Why the drop function's parameter has such a type is not
known yet.

It costs time only; the answers are right.
