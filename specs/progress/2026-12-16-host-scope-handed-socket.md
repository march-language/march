# Host scopes: using a handed socket is not `cap_host_unproven`

From `specs/todos/2026-11-09-host-scope-phase-2.md` ("Opaque connection handles"; the rest of
that bullet and file stay open).

A module with a host scope (`needs IO.NetConnect("api.example.com")`) that called
`Socket.write(s, data)` or `Tls.connect(s, ctx, name)` on a socket it was handed was refused:
"`Socket.write` reaches the network, and the compiler cannot see where it connects". That was
right while a connection was an integer anyone could make up. Since ocap phase 2b the handle
types are opaque and the raw descriptor builtins are stdlib-only, so a handle comes only from a
checked open, under the authority of the code that opened it (the rule
`specs/lang/capabilities.md` already states for `needs ()` functions).

`lib/tir/net_scope.ml` now keeps a second reach set, `reaches_connect`: functions that reach a
builtin which opens or addresses a connection (`Net_dest` `Url`, `Host`, `Unknown`), as opposed
to one that acts on an open handle (`Handle`). A call from a scoped module to an unannotated
stdlib function outside that set needs no destination evidence. Everything else is unchanged:
`Socket.connect`, the `HttpClient` entry points, a user helper, and a network function passed
as a value are judged as before.

This makes the check accept more, not less, so no existing program is newly rejected.

Tests (`test/test_cap_net_scope.ml`): `handed socket ok` and
`tls_connect on a handed socket ok` are the two cases that used to pin the refusal
(`handle unproven`, `tls_connect unproven`), now `accepts`; `own dial still judged` pins that a
scoped module dialing another host itself is still refused.
