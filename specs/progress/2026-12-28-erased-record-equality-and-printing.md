# `[P2]` `==` and `to_string` on a record of unknown shape, compiled

```march
let r = record_from_list([("a", 1), ("b", 7)])
let t = record_from_list([("a", 1), ("b", 7)])
println(bool_to_string(r == t))   -- true interpreted, false compiled
println(to_string(r))             -- { a: 1, b: 7 } interpreted, #<tag:0> compiled
```

Found while fixing `specs/progress/2026-12-28-record-update-unknown-fields.md`;
older than that change.

`march_poly_eq` compares two heap cells it cannot classify by pointer, and
`march_value_to_string` prints their tag. Both could use the shape id in the
header pad word (`rec_shape_of`, `runtime/march_records.h`): same field names,
then compare or print field by field by kind. Printing has to match the
interpreter's byte for byte.

## Fixed (2026-12-31)

`march_poly_eq` and `march_value_to_string` read the shape id in the header
(`march_record_eq_erased`, `march_record_to_string_erased` in `runtime/march_ctor_desc.h`,
used by the wasm runtime too). An actor's cell also has tag 0; its field names start with
`$`, so it stays outside this.

The test found two older bugs, fixed here as well:

- Compiled, `==` in a generic function on two different actors was true. `Pid` has no
  comparison function to derive, and the fallback, `march_poly_compare`, answers 0 for
  values it cannot order. `==` now falls back to `march_poly_eq`
  (`lib/tir/llvm_emit_arith.ml`).
- Interpreted, two records with the same fields added in another order were unequal.
  `structural_eq` in `lib/eval/eval_runtime.ml` matches fields by name.

Not covered: `specs/todos/2026-12-31-erased-record-bool-and-niche-fields-print-raw.md`.

Test: `test/native/erased_record_eq_to_string.march`, compiled and interpreted.
