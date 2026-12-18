# `Actor.reply` in statement position: the result type is left unresolved

Found while adding `test/snapshots/src/typed_call.march` (typed `Actor.call`, plan
`specs/plans/2026-12-17-typed-actor-call-plan.md` Task 9).

In an actor handler, a call to `Actor.reply(r, v)` or `Actor.reply_untyped(r, v)`
used as a statement (its value discarded) records an unbound type variable for
the call in the type map. A plain user function called the same way does not.
Lowering converts it to `TVar "_<id>"`, so:

- Perceus treats the discarded `Unit` result as counted and emits `dec_rc` on
  it. That is harmless, because a Unit is an immediate and `march_decrc` ignores it, but it is wasted work.
- The TIR names the typechecker's tvar id, which differs between two runs in one
  process. The snapshot determinism canary (`test_double_run_determinism` in
  `test/test_snapshots.ml`) fails on any corpus program with such a call.
  `typed_call.march` binds the result `let u : Unit = ...` to avoid it.

The same is true of `Actor.reply_untyped` on main, so it predates the typed
form. Likely cause: the stdlib `Actor` wrappers reach a module through the
registry with a result type that is not tied to `Unit`. Check the call site's
type in `type_map` and the scheme the registry gives `Actor.reply`.

Done when: a handler statement `Actor.reply(r, v)` lowers with type `Unit`, the
workaround in `typed_call.march` is removed, and the canary passes.
