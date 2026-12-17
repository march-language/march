`[P2]` `affine` is a property of a binding, not of a type: a plain-typed parameter takes the value over (2026-12-16)

**Done 2026-12-16: option 1, `always_affine type`** (the owner's choice, relayed by the
coordinating session). See "What was done" at the end.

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

## What was done

`always_affine type T = ...` (and `always_affine opaque type`, and the record form) is the
affine twin of `always_linear type`. Every binding of `T` is affine, in every module, with
no qualifier: the linearity is in the type's name, so T-LinCoerce has nothing to strip.

- **Lexer / parser**: keyword `always_affine` (`ALWAYSAFFINE`), three productions mirroring
  `always_linear`'s.
- **AST**: no new node. `DAlwaysLinearType` gained a first field, the linearity (`Linear` or
  `Affine`). Every match site in `lib/`, `forge/`, `lsp/` and `test/` got the extra field;
  only the typechecker and the formatter read it. `--dump` JSON adds `"affine": true` for the
  affine form and is unchanged for the linear one.
- **Typechecker**: the names are registered in the same list as `always_linear` types
  (`env.always_linear_types`), under `always_affine_key`, so the pre-pass, the declaration
  arm, nested modules and imported modules all cover it. `resolves_always_affine` feeds
  `contains_affine` and `field_linearity`; `held_lin`, already asked at every binding site,
  then gives `Affine`. No second code path.
- **Formatter**: prints `always_affine type` / `always_affine opaque type`.
- **Tree-sitter**: `optional(choice('always_linear', 'always_affine'))` in `_type_def`, the
  keyword in `highlights.scm`, a corpus case; `scripts/check-tree-sitter.sh` passes.
- **`HttpClient.Connection`** is `always_affine opaque type`. Its helpers needed no change:
  `conn_request` and `conn_close` match on `conn` once, and the parts are ordinary values.

The repro above with `always_affine opaque type Conn` is rejected inside `two`
(`linear_used_twice`). Tests: `test/errors/linear_used_twice_36` (the `HttpClient` form),
`linear_used_twice_37`, `linear_generic_param_12`; `specs/lang/types/accept/t466`.

Not done:

- The LSP and `forge cap` still describe such a type as "always linear" (hover text, the
  semantic-token modifier, the `always_linear:` list). They are correct that it is tracked;
  the word is wrong.
- A module-level `let` of an `always_affine` type is not refused (`linear_module_let` covers
  linear types only).
- The smaller limits listed above (scalars, type variables, record fields in
  `contains_affine`) are unchanged; they concern per-site qualifiers, not `always_affine`
  types.
- Per-site `affine T` on a plain type still coerces at a call, by design.
