# `[P3]` Compiled `to_string` of an erased record prints a Bool as 1 and some variants as their payload

```march
let r = record_from_list([("ok", true)])
println(to_string(r))             -- { ok: true } interpreted, { ok: 1 } compiled
```

The shape's kind for a field is `i` for Int, Bool, Unit and Atom alike, so the runtime
cannot tell them apart. In the same way, a field holding a variant stored without a cell of
its own (`Some(3)`, a one-field newtype) prints as its payload (`3`), and `None` as `nil`.
Equality is not affected when both records have the same types.

Found while fixing `specs/progress/2026-12-28-erased-record-equality-and-printing.md`.
A fix needs the shape to carry a finer kind per field.
