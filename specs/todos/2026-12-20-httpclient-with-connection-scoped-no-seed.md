`[P3]` `scoped` on `HttpClient.with_connection`'s callback would catch no escape (2026-12-20)

Split off `specs/progress/2026-12-16-scoped-and-affine-callback-param.md`, which made
`scoped affine T` parse. What remains of that todo: mark
`HttpClient.with_connection(client, url, callback : scoped affine Connection -> r)` and give
`request_on` a signature with a capture variable so the returned connection keeps the scoped
name.

Probe (2026-12-20, stdlib edited locally): with the callback `scoped Connection -> r` or
`scoped affine Connection -> r`, this checks clean:

```march
actor Keeper do
  state { n : Int }
  init { n: 0 }
  on Keep(c : HttpClient.Connection) do state end
end
fn main() needs IO.Console, IO.Network, IO.Spawn do
  let keeper = spawn(Keeper)
  let _ = HttpClient.with_connection(HttpClient.new_client(), "http://127.0.0.1:1",
    fn conn -> send(keeper, Keep(conn)))
  ()
end
```

The same shape through a user function `with_sess(s : Socket, f : scoped Sess -> r)` that
wraps a socket PARAMETER is `capture_escape`. Likely cause, by reading
`Capture.mark_scoped`: the scoped name is seeded from `T.held p`, the capture variables the
callback's parameter type holds in the callee's scheme. `with_connection` builds the
`Connection` around a socket it opens itself (`HttpTransport.connect`), so the parameter
holds no variable, `seeds = []`, and nothing is tracked. `File.with_open` works: find out
how its handle gets a seed (a written signature?) and give `with_connection` the same.

Done when the program above is `capture_escape` with the stdlib marked, the
`with_connection` doc example still checks, and `request_on`'s returned connection is still
tracked as the scoped name. Check `stdlib/lemmas.verified` under z3 4.16.0 after the stdlib
edit.
