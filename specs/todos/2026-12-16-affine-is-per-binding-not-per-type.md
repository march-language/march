`[P2]` `affine` is a property of a binding, not of a type: a plain-typed parameter takes the value over (2026-12-16)

Left open on purpose when the two affine tracking gaps were fixed
(`specs/progress/2026-12-16-affine-value-in-tuple-untracked.md`,
`specs/progress/2026-12-16-affine-value-through-type-variable-untracked.md`). It needs a
decision, not a patch.

`linear T` and `affine T` unify with plain `T` everywhere (T-LinCoerce,
`specs/lang/core-march-types.md` section 2.9.4). So a function whose parameter is written
with the plain type receives an ordinary value and may copy it, and nothing at the call
site objects:

```march
mod T do
  mod A do
    opaque type Conn = MkConn(Int)
    fn with_conn(f : affine Conn -> r) : r do f(MkConn(1)) end
    fn req(conn : affine Conn, x : Int) : (affine Conn, Int) do
      match conn do MkConn(n) -> (MkConn(n), x) end
    end
  end

  fn two(c : A.Conn) : (A.Conn, A.Conn) do (c, c) end

  fn main() do
    A.with_conn(fn conn ->
      let (c1, c2) = two(conn)
      let (_, a) = A.req(c1, 1)
      let (_, b) = A.req(c2, 1)
      a + b)
  end
end
```

`march --check` accepts this (checked 2026-12-16, after the fixes). `opaque` hides the
constructor, not the type name, so code outside the defining module can write `two`. The
same holds for `linear h : Res` with a plain `Res`. It does not hold for an `always_linear`
type: there the parameter `c` is linear by its type, and `(c, c)` is rejected inside `two`.

This transparency is used on purpose: a function like `sink(s : Res)` is how a per-site
linear value is consumed, and `HttpClient`'s private helpers take `conn : Connection` to
read its parts.

So today `affine` catches accidental reuse. It is not a guarantee a library can build an
unsafe resource on. For `HttpClient.Connection` that is acceptable: a copied connection
either still works or reconnects.

## Options

1. **`always_affine type`**, the sibling of `always_linear type`: every binding of the type
   is affine by its name, with no per-site qualifier. `two` above is then rejected in its own
   body. The checker side is small (`resolves_always_linear` and `held_lin` already have the
   shape). It is new surface syntax: parser, tree-sitter grammar, formatter, docs.
   `HttpClient.Connection` would become `always_affine opaque type`, and the `affine`
   qualifiers in its signatures could go.
2. **Refuse the coercion at a call**: passing a tracked `affine`/`linear` value to a
   parameter whose declared type is the plain type is an error unless the parameter says
   `affine`/`linear`. Closes the hole with no new syntax, but every consumer of a per-site
   linear value (`sink(s : Res)`) must then be annotated. How much existing code that
   breaks has not been measured.
3. **Leave it**, and say in `specs/lang/linear-types.md` that a per-site qualifier guards a
   binding, and that a type whose every value must be guarded should be `always_linear`.
   (The page says this now.)

Smaller limits of the same fixes, to fold into whichever option is taken:

- a tracked value of a scalar builtin type (`linear n : Int`) is not carried into a tuple or
  a generic call;
- a tracked value whose type is still a type variable (`linear x : a`) is not carried
  either: `fn wrap(linear x : a) do (x, 1) end` returns a plain tuple type;
- `contains_affine` does not look into record fields; a record's `linear`/`affine` fields
  are tracked by the per-field sentinels only.
