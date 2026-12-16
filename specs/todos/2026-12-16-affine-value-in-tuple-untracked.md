`[P2]` An affine value put into a tuple is no longer tracked (2026-12-16)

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
