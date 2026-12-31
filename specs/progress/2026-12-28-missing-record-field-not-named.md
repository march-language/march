# A record literal with a missing field: the error does not say which

```march
mod Miss do
  needs IO.Console
  type Opts = { name : String, fast : Bool, target : Option(String) }
  fn label(o : Opts) : String do o.name end
  fn main() needs IO.Console do
    println(label({ name: "a", target: None }))
  end
end
```

`fast` is missing. The error does not name it, and blames a field that is
fine:

```
expected `Opts` but got `{ name : String, target : Option(a) }`. [type_mismatch]
Field `target` mismatches: expected `Option(String)` but got `Option(a)`.
```

`Option(a)` with `a` unsolved does fit `Option(String)`. With
`target: Some("x")` the "Field ..." line is gone, and nothing says what is
wrong. A useful message is "`fast : Bool` is missing" (and, the other way
round, "`Opts` has no field `x`"). The note comes from the mismatch report in
`lib/typecheck/typecheck_unify.ml`; it compares the fields both records have,
and should first compare the two sets of names.

## Fixed (2026-12-31)

`record_fields_note` (`lib/typecheck/typecheck_unify.ml`) compares the two sets of names
first. It names the missing fields with their types, then the fields the type does not
have, and compares the types of shared fields only when the names agree. Of those it
prefers a field that cannot fit over one that is only unsolved.

Tests: `test/errors/type_mismatch_71`, and the new line in `type_mismatch_21`.
