`[P2]` Host scopes, phase 2: bound dependencies' own code, and the phase-1 cuts.

Phase 1 shipped (`specs/progress/2026-11-09-host-scoped-network-capabilities.md`). Open:

- **Scoped `main` grant.** `fn main(c : Cap(IO.NetConnect("api.example.com", methods(get))))`
  bounds the whole program, dependencies included. Without it a dependency's own code
  (an actor it starts, a function nothing of yours calls) is bounded only by its own
  self-declared `needs`.
- **Audit.** Hosts and methods in `forge.caps.lock`, `forge audit`, `forge cap inspect`
  and the embedded capability manifest; a widened host list counts as a widening.
- **Scoped per-function bounds** (`fn f() needs IO.NetConnect("x")`): needs `fn_needs`
  to carry scopes in the AST.
- **Redirect guard through another module.** A scoped module calling another module's
  `HttpClient`-calling helper is refused today (`cap_host_unproven`); the twin rewrite
  would have to clone the helper chain per scope.
- **Opaque connection handles.** Integer fds were forgeable, so handle-taking calls and the
  stdlib server APIs are refused in scoped modules. Unblocked since ocap phase 2b Task 10
  (2026-11-12): the raw descriptor builtins are stdlib-only, so a `Socket` / `Tls.TlsConn` a
  module holds came from a checked open. The client half is done (2026-12-16,
  `specs/progress/2026-12-16-host-scope-handed-socket.md`): `Socket.write` / `Tls.connect` on a
  socket a scoped module was handed is accepted. Still refused: the stdlib server APIs.
- **Per-role grants** for protocol roles.
- **Call-site spans.** Violations point at the module (post-lowering TIR has no spans).
- **Actor messages to a handed-in pid.** A scoped module sending a message to an actor
  in an unscoped module (pid supplied by `main`) is not checked against the sender's
  scope (review 2026-11-09, I1): a confused-deputy route, documented as a limit.
- **Host-less `@[net_dest]` on a host parameter** is rejected; a host+port judge would
  make TCP wrappers annotatable (review I4).

Update 2026-11-22 (re-checked on `40f901bab`): ocap phase 4's run-time authority closes two
bullets in the `needs` spelling. A scoped grant on `main`
(`needs IO.NetConnect("api.example.com")`) bounds a dependency's unscoped code at run time
(`IO.NetConnect("evil.example.org:80") refused by the launch grant`), and a scoped
per-function bound is enforced (`refused by function scoped's needs`). The `Cap(...)`
parameter spelling in the first bullet is retired in ocap phase 7. Per-role grants also wait
on phase 7. The other bullets are open.
