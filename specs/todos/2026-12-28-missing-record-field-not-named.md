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
