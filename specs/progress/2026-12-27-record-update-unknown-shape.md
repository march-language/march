# `{ r with ... }` on a record whose shape is known only at run time

`record_from_list` and `record_put` return `'a`: the fields are not in the type.

```march
let r = record_from_list([("a", 1), ("b", 7)])
let s = { r with b: 5 }
s.b      -- 5 interpreted, 1 compiled
s.a      -- refused: "This record does not have a field called `a`"
```

## Fixed (2026-12-27)

**The type of an update.** `infer_expr`'s `ERecordUpdate` arm unified a base of
unknown type with a record of the updated fields alone, so `s : { b : Int }`. Codegen
then read `s.b` from slot 0. That constraint is right for a parameter (`fn f(r) do
{ r with b: 5 } end`): it is what checks the field's type. It is wrong when nothing can
ever say what the record is. The two are told apart by level, as `let` does to
generalize: the base is inferred one level down, and a type variable still at that level
is reachable from nothing in scope. The update then keeps the base's type, and the
field reads go by name at run time (`march_record_field_dyn`).

**A Float field read by name.** `march_record_field_dyn` returned the raw bits of the
double, and compiled code unboxes the result, so `r.q +. 1.0` was a SIGSEGV. It returns
a Float box now. A read that is bound at type Float calls
`march_record_field_dyn_float`, which returns the double and allocates nothing. A read
whose type stays unknown leaves its 24-byte box unreleased: the result of a projection
is borrowed, so nothing owns the box.

Test: `test/native/record_from_list_update.march`, natively and on wasm32
(`scripts/test-wasm-islands.sh`).
