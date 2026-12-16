`[P2]` An affine value returned through a type variable comes back untracked (2026-12-16)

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
