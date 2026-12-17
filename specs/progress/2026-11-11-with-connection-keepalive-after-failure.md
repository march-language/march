`[P3]` # `HttpClient.with_connection` stops keep-alive after one failure (2026-11-11)

**Fixed 2026-12-16** with option 2 below (the connection is threaded through the callback as
an affine value): see `specs/progress/2026-12-16-with-connection-affine-connection.md`.

Found in review of ocap phase 2b, Task 6 (ruling R13: file, don't fix).

`with_connection(client, url, callback)` opens one `Socket` and hands `callback` a
`do_request` that runs `run_on_scoped(s, ...)` on it. When a request on `s` fails,
`transport_keepalive` closes `s` and retries on a fresh connection from
`reconnect_and_retry`, but that new socket is returned only inside
`transport_keepalive`'s `Ok((socket, resp))` and dropped by `run_on_scoped`. Every later
`do_request` in the same callback still uses the closed `s`: `HttpTransport.request_on` gives
`Err(Closed)` at once, and the request is sent on yet another new connection, which is dropped
too. So after the first failure each request costs a connect, and keep-alive is gone for the
rest of the callback.

Before Task 6 the same path reused the closed descriptor NUMBER, which could by then name
another connection; now it fails safely, but still without keep-alive.

Fix: keep the current socket in mutable state shared by `do_request` (or thread it through
the callback), replacing it with the socket `transport_keepalive` returns.

## Looked at on 2026-12-16 (release bug sweep): not fixed, needs a design decision

Still reproduces by reading the code: `run_on_scoped` closes the replacement socket after the
one request it served (`if handle_is_closed(s) do Socket.close(used)`), and each later
`do_request` goes through `reconnect_backoff`.

The fix sketched above needs a mutable cell that `do_request` can share between calls. March
has none that fits today:

- There is no plain reference cell. The only shared mutable state is a `Vault` table, and every
  `vault_*` builtin needs `IO.Mut`. `HttpClient` declares no `needs`, so using a Vault here
  adds `IO.Mut` to `with_connection` and to every caller's `needs`: a breaking change.
- Threading the socket through the callback (`do_request(conn, req) -> (conn, result)`) changes
  the public signature of `with_connection`: also breaking.
- Moving the new descriptor into the old handle `s` (so `s` stays the one live socket) needs a
  new handle builtin (`handle_detach` exists, a "re-attach" does not) in the typechecker, the
  interpreter, the C runtime, LLVM codegen and the JS runtime. It also changes what
  `handle_is_closed(s)` means after a close, which `Socket` relies on.

The third option keeps the API and the capability set, and is probably the right one, but it
is a new runtime primitive, not a stdlib fix. Decide between the three before doing it.
A test for the fix: a server that drops the first connection and then serves keep-alive
requests while counting accepted connections; three `do_request` calls should cost two
connections, and cost four today (`test/native/http_keepalive_retry_count.march` has the
server shape).
