# `HttpClient.with_connection` hands its callback an affine connection (2026-12-16)

Closes `specs/progress/2026-11-11-with-connection-keepalive-after-failure.md` (was a todo)
with the option the owner chose on 2026-12-16: thread the connection through the callback
as an affine value. It is a breaking change to `with_connection`.

## The bug

`with_connection(client, url, callback)` gave `callback` a `do_request` closure over the
socket it opened. When a request failed, `transport_keepalive` closed that socket and
retried on a new one, but `run_on_scoped` closed the new socket after the one request it
served. The closure still held the first, closed socket, so every later request opened its
own connection. After one failure, three requests cost four connections.

## The API now

```march
opaque type Connection                                   -- socket + client + host scope

fn with_connection(client, url, callback : affine Connection -> r)
  -- Result(r, HttpError), as before
fn request_on(conn : affine Connection, req) : (affine Connection, Result(Response(String), HttpError))
fn close(conn : affine Connection) : ()
```

```march
HttpClient.with_connection(client, url, fn conn ->
  let (conn, r1) = HttpClient.request_on(conn, req1)
  let (conn, r2) = HttpClient.request_on(conn, req2)
  HttpClient.close(conn)
  (r1, r2))
```

- `request_on` returns the connection to use next. After a reconnect it holds the new
  socket (the old one is closed by `keepalive_backoff`), so later requests reuse it. When
  every attempt failed it holds the closed socket, and the next `request_on` opens a new
  one without spending a retry, as before.
- The engine is the private `send_on_scoped`, which returns `(socket, result)`.
  `run_on` (public, takes a raw `Socket`) keeps its behaviour through `run_on_scoped`: a
  replacement connection serves one request and is closed.
- `Connection` is opaque and every public function takes it as `affine`. A lambda passed
  as `callback` gets an affine parameter from the signature, and the `conn` in the tuple
  `request_on` returns is affine too. Private helpers (`conn_request`, `conn_close`) take
  it as a plain `Connection`, so they can read its parts.

## What the compiler rejects, and what it does not

Rejected with `linear_used_twice` (checked by hand; the first is the golden
`test/errors/linear_used_twice_33`):

- a second `request_on` on a `conn` already used;
- the same through an alias (`let c = conn`), through a helper function with an
  unannotated parameter, and through a named function used as the callback;
- capturing `conn` in a closure (`linear_captured`).

Accepted: dropping `conn`, on a `let?` early return or on one branch of an `if`.

Two gaps in affinity tracking were found here, filed, and fixed on the same branch:

- `conn` put into a tuple and the tuple destructured twice gave two usable copies
  (`specs/progress/2026-12-16-affine-value-in-tuple-untracked.md`);
- `HttpClient.with_connection(client, url, fn conn -> conn)` returned the connection
  through the type variable `r`, untracked
  (`specs/progress/2026-12-16-affine-value-through-type-variable-untracked.md`). This is
  now `linear_generic_param`, so the connection cannot leave the callback through its
  result. That is most of what `scoped` would have added.

One more hole was closed after that with a new declaration, `always_affine type`
(`specs/progress/2026-12-16-affine-is-per-binding-not-per-type.md`): `Connection` is now an
`always_affine opaque type`, so a function that takes a plain `HttpClient.Connection`
parameter gets an affine parameter and cannot copy it.

A copied `conn` is safe at run time. If its socket is still open the request goes out on
it; if it was closed, `request_on` opens a new connection for that request. The worst case
is the old cost (one connect per request), never a use of a wrong descriptor.

## `scoped` did not make it in

The plan was to mark the callback parameter `scoped` as well, so a `conn` that leaves the
callback is a `capture_escape`. Two things block it today
(`specs/todos/2026-12-16-scoped-and-affine-callback-param.md`):

1. There is no spelling for a parameter that is both. `f : scoped affine Connection -> r`
   and `f : scoped (affine Connection) -> r` are parse errors (`SCOPED; t = ty_atom` in
   `lib/parser/parser.mly`).
2. `scoped Connection -> r` alone parses, and the escape check does follow the handle
   inside the wrapper type (in a probe with a toy type, `fn conn -> conn` was rejected,
   and so was a `conn` returned after a request once the request function was written
   `(conn : Conn needs c, ...) : (... needs c)`). But then the lambda parameter is not
   affine, and a stale `conn` is accepted again.

Affinity is what fixes the bug, so that is what shipped. `specs/todos/2026-11-25-ocap-scoped-function-valued-callback-params.md`
is updated: the callback no longer gets a function, but a `conn` that leaves the callback is
still not rejected.

## Closing

`with_connection` closes the socket it opened when the callback returns. It cannot know
about a socket a reconnect opened: the callback does not hand its `conn` back (it may have
dropped it), and March has no shared mutable cell to record it in without `IO.Mut`. That
socket is released when its `conn` is dropped: at once in a compiled program
(`runtime/march_handle.c`), at a later garbage collection in the interpreter
(`lib/eval/eval_handle.ml`). `HttpClient.close(conn)` closes it at a known point. The doc
string says all this.

## Capability checker

- `with_connection` keeps `@[net_dest(url)]`, its private twin `with_connection_scoped`
  (trailing `scope`) and its row in `redirect_capable` (`lib/caps/net_dest.ml`). The twin
  puts the caller's scope into the `Connection`.
- `request_on` takes no URL, so in a host-scoped module the compile-time check had nothing
  to read and refused it (`cap_host_unproven`). The old `do_request(req)` was a call through
  a function value, which the check does not follow. `Net_dest.scope_carried` now names
  `HttpClient.request_on`, and `lib/tir/net_scope.ml` lets such a call through: each
  request is checked at run time against the scope in the connection (`hc_check_request`
  in `send_on_scoped`, and the redirect guard), in compiled binaries, as before.
- A connection opened in an unscoped module and handed to a scoped one carries no scope.
  This is the rule for a closure handed in as a parameter, and `specs/lang/capabilities.md`
  says so.

## Tests

- `test/native/http_keepalive_reconnect_reuse.march` (compiled, dune rule in `test/dune`):
  a March server drops the first connection, then serves keep-alive requests and counts
  accepted connections. Three requests: 4 connections with the old API (seen before the
  change), 2 now. It also checks that a module scoped to `methods(get)` gets
  `MethodRefused` for a POST sent with `request_on`.
- `test/test_http_keepalive_reuse.ml` (suite `stdlib`, group `http_keepalive_reuse`): the
  same client against a server thread in the test process, interpreted and compiled; both
  must see 2 connections. The native fixture cannot run interpreted, because the
  interpreter's `Task.async` runs its function to the end before returning.
- `test/errors/linear_used_twice_33`: a stale `conn` is a compile error.
- `test/test_cap_net_scope.ml`: `request_on` in a host-scoped and a path-scoped module
  compiles; `with_connection` to a host outside the scope is still refused.
- Ported: `test/native/http_keepalive_retry_count.march`, `bench/http_get.march`,
  `bench/http_get_keepalive.march` (the two bench files did not parse before this change
  and still do not, for unrelated reasons; they are skip-listed in `test/test_bench_gate.ml`).
