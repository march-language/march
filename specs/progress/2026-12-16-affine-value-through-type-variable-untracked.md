`[P2]` An affine value returned through a type variable comes back untracked (2026-12-16)

**Fixed 2026-12-16** (same branch as the `HttpClient` change). See "The fix" at the end.

Found while making `HttpClient.with_connection` hand its callback an affine connection
(`specs/progress/2026-12-16-with-connection-affine-connection.md`).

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
    let c = A.with_conn(fn conn -> conn)   -- r := Conn
    let (_, a) = A.req(c, 1)
    let (_, b) = A.req(c, 1)               -- accepted
    a + b
  end
end
```

Expected: `c` is affine (the callback returned an affine value), so the second
`A.req(c, 1)` is `linear_used_twice`. Actual: `march --check` accepts it. A `let` whose
right-hand side is a call declared to return `linear T` is tracked (finding L8 in
`specs/lang/linear-types.md`); here the result type is the variable `r`, and the wrapper is
lost when `r` is solved.

For `HttpClient.with_connection` this lets a connection leave its callback (the socket
`with_connection` opened is closed by then; a later `request_on` on it reconnects). Marking
the callback parameter `scoped` would reject the escape, but `scoped` and `affine` cannot be
combined yet: `specs/todos/2026-12-16-scoped-and-affine-callback-param.md`.

## The fix

What a linear value in a type variable means was decided on 2026-09-13 (Option B,
`specs/progress/2026-09-13-linear-generic-code-and-containers.md`): a type variable is
unrestricted, so a function that is generic in a value it receives may drop or copy it, and
instantiating that variable with a linear type is an error (`linear_generic_param`) unless
the function opted in with `linear x : a`. With an `always_linear` type the program above
was already rejected that way. No new decision was needed; affine values and values marked
at the binding site were just not under the rule:

- the lambda's result `conn` had the plain type `Conn`, so `r` was solved to `Conn`.
  `moved_ty` (see `specs/progress/2026-12-16-affine-value-in-tuple-untracked.md`) now gives
  a moved tracked value the type `affine Conn`, in a lambda body, a block's last
  expression and a function argument;
- `check_linear_instantiations` asked `contains_linear` only. It now also refuses a
  consumed type variable instantiated with a type that is or holds an affine value. The
  message says "is affine".

So `with_conn(fn conn -> conn)` is `linear_generic_param`: `with_conn` is generic in what
its callback returns. The same rule now refuses `dup(s)` for `s : affine Res` or
`linear s : Res` with `fn dup(x : a) : (a, a)`, which returned two usable copies before.
For `HttpClient.with_connection` this means the connection cannot leave the callback
through the result, alone or inside a tuple, list or variant.

An affine value could be dropped by a generic function without harm, but the check cannot
tell a function that drops from one that copies, so affine gets the same refusal as linear.

Tests: `test/errors/linear_generic_param_10` (this program) and `linear_generic_param_11`
(`dup`); both printed no diagnostic before the fix.
