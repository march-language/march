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
