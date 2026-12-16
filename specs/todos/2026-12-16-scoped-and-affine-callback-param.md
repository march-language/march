`[P3]` A callback parameter cannot be both `scoped` and `affine` (2026-12-16)

Found while making `HttpClient.with_connection` hand its callback an affine connection
(`specs/progress/2026-12-16-with-connection-affine-connection.md`). The connection should
also be `scoped`, so a callback that returns or stores it is a `capture_escape`, as for
`Socket.with_connection`. It shipped affine only.

What blocks it:

1. **No spelling.** Both of these are parse errors:

   ```march
   fn with_conn(f : scoped affine Conn -> r) : r do ... end
   fn with_conn(f : scoped (affine Conn) -> r) : r do ... end
   ```

   The rule is `SCOPED; t = ty_atom { TyScoped t }` in `lib/parser/parser.mly`, and an
   `affine T` is not a `ty_atom`, with or without parentheses.

2. **`scoped` alone drops the affinity.** `f : scoped Conn -> r` parses, and the escape
   check works on a type that wraps a `Socket`: `with_conn(s, fn conn -> conn)` is rejected
   (`capture_escape`), and so is a `conn` returned after going through
   `fn req(conn : affine Conn needs c, x : Int) : ((affine Conn, Int) needs c)` (in the
   probe that signature was itself reported `capture_exceeds_signature`, because `req`
   rebuilt the value around the socket; not looked into further). But the lambda's
   parameter is then an ordinary value, so using `conn` twice is accepted.

What it needs: a grammar for the combination (`scoped affine T`, in either order), with
`TyScoped (TyLinear (Affine, t))` handled where the typechecker binds a lambda parameter
from the expected arrow type (`bind_lam_param`) and where `mark_scoped` in
`lib/typecheck/capture.ml` seeds the scoped name. A grammar change also needs the
tree-sitter grammar and its fixtures (`scripts/check-tree-sitter.sh`).

Less urgent since the same day: a `conn` returned from the callback (alone, or inside a
tuple, list or variant) is now refused by the affine rules (`linear_generic_param`,
`specs/progress/2026-12-16-affine-value-through-type-variable-untracked.md`). What `scoped`
would still add is the other ways out: a `Vault` table, an actor message, a function the
compiler does not follow.

Then: mark `HttpClient.with_connection`'s callback `scoped affine Connection -> r`, and
write `request_on`'s signature with a capture variable so the returned connection keeps
the scoped name.
