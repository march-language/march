# `[P3]` `record_put` with a computed key keeps the record's type

```march
let k = "a"
let r = record_put({ x: 1 }, k, 5)
r.x        -- 1 interpreted, 5 compiled
```

`record_put : a -> String -> b -> a`. With a literal key the typechecker works
out the result's fields (`specs/progress/2026-12-28-record-update-unknown-fields.md`).
With a computed key it cannot, and the result keeps the type of the record it was
given, which is right only when the key is one of its fields and the value has
that field's type.

Giving the result an unknown type is correct for reads and updates. It would
lose `==`, `to_string` and interface dispatch on the result, which work today
when the key exists, so `2026-12-28-erased-record-equality-and-printing.md`
comes first.

The same trust applies to a record of unknown shape that is given a type by
hand: `let r : { b : Int } = record_from_list([("a", 1), ("b", 7)])` compiles
to a read of slot 0. A shape check where such a value meets a record type would
catch both.
