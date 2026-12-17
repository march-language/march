`[P2]` An affine value put into a tuple is no longer tracked (2026-12-16)

**Fixed 2026-12-16** (same branch as the `HttpClient` change). See "The fix" at the end.

Found while making `HttpClient.with_connection` hand its callback an affine connection
(`specs/progress/2026-12-16-with-connection-affine-connection.md`).

An affine binding that is moved into a tuple can be taken out twice:

```march
mod T do
  mod A do
    opaque type Conn = MkConn(Int)
    fn with_conn(f : affine Conn -> r) : r do f(MkConn(1)) end
    fn req(conn : affine Conn, x : Int) : (affine Conn, Int) do
      match conn do MkConn(n) -> (MkConn(n), x) end
    end
  end

  fn main() do
    A.with_conn(fn conn ->
      let p = (conn, 1)
      let (c1, _) = p
      let (c2, _) = p          -- accepted: `p` is an ordinary value
      let (_, a) = A.req(c1, 1)
      let (_, b) = A.req(c2, 1)
      a + b)
  end
end
```

Expected: the second destructuring of `p` (or the second use of what it yields) is
`linear_used_twice`. Actual: `march --check` accepts it.

The direct forms are caught: a second use of `conn`, an alias (`let c = conn`), a helper
with an unannotated parameter, a closure capture. A record with a `linear`/`affine` field
is tracked per field (`specs/lang/linear-types.md`, "Linear Record Fields"); a tuple (and
probably a list or a constructor argument) holding an affine value is not.

For `HttpClient.Connection` the gap costs nothing at run time (a stale connection either
still works or reconnects), but it means "at most once" is not a guarantee a library can
build an unsafe resource on.

## The fix

The checker already tracked a binding whose TYPE is linear or holds a linear value
(`holds_linear`, Option B of `specs/progress/2026-09-13-linear-generic-code-and-containers.md`):
with an `always_linear` type this exact program was rejected. Two things kept an affine
value, and a value marked `linear` only where it is bound, outside that rule.

1. **The containment rule looked for `linear` only.** `(affine Res, Int)` held nothing, so
   `let p = mk()` with `fn mk() : (affine Res, Int)` bound an ordinary `p`.
   `contains_affine` and `held_lin` (`lib/typecheck/typecheck_unify.ml`) now give such a
   binding `Affine`, at every site that asked `holds_linear`: a `let`, a pattern binding, a
   function or lambda parameter, a pending lambda parameter, and the rule for which
   components of a destructured value inherit (`inherits_linearity`).
2. **A qualifier written at the binding site was not in the type.** `c : affine Conn` and
   `linear h : Res` are stored at the plain type, so `(c, 1)` had type `(Conn, Int)`.
   `moved_ty` (`lib/typecheck/typecheck.ml`) puts the qualifier back on the type where the
   value is moved: a tuple component, a constructor or function argument (the fallback arm of
   `check_expr`), the last expression of a block, and a lambda body. So `(c, 1)` is
   `(affine Conn, Int)` and rule 1 applies.

Not carried, on purpose: a type that is already linear by itself; a session channel (own
accounting); a type that is still a type variable (`linear x : a` in a generic function);
and the scalar builtins `Int`, `Float`, `Bool`, `String`, `Atom`, `Char`, `Byte`, where
`n + 1` would otherwise be tracked as the same resource as `n`.

Now rejected: the program above, the same with `linear s : Res`, `match (c, 1) do (x, _) ->`
with `x` used twice, `let o = Some(c)` matched twice, and a declared `(affine Res, Int)`
result destructured twice. Still accepted: each holder used once, and the plain parts of
such a tuple used freely (`specs/lang/types/accept/t465_affine_moved_value_single_use`).

Tests: `test/errors/linear_used_twice_34` (this program), `linear_used_twice_35` (declared
tuple result); both printed no diagnostic before the fix.

What is still open is a different thing, filed as
`specs/progress/2026-12-16-affine-is-per-binding-not-per-type.md` (since closed with `always_affine type`): a function whose parameter
has the plain type takes the value over and may copy it.
