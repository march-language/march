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

## Fixed 2026-12-20

Only a check without the stdlib had it. With the stdlib loaded (every real compile), the
call already lowered as `Actor.reply : (Actor.Reply(Int), Int) -> ()` (checked by printing
the lowered callee of each block statement). The snapshot harness typechecks without the
stdlib, so `Actor` reaches it through `Module_registry`, and
`Typecheck_env.load_module_into_env` binds every export of an eagerly loaded module as an
unconstrained placeholder (`specs/todos/2026-11-26-registry-fn-exports-untyped-outside-lazy-stdlib.md`):
nothing tied the call's result to `Unit`. `Actor.reply_untyped` is unannotated, so it is
the same there and stays so.

Two changes:

- `prebind_fn_scheme` builds a scheme from the qualified builtin types `Actor.Reply` and
  `Actor.Request`; it declined every qualified name, so `Actor.reply`, `abandon` and `ack`
  had no declared scheme even in a real compile's pass 1.
- `Stdlib_manifest.typed_registry_exports` (`actor.march`): an eagerly loaded module the
  registry route still binds at its annotated signatures. `Actor`'s annotations name
  builtin types only, so the stdlib-less check sees what the full one does. This is a
  narrow step on the 2026-11-26 todo, which stays open for the rest of the stdlib.

`test/snapshots/src/typed_call.march` calls `Actor.reply(reply_to, c)` as a statement
again; the goldens show it with no `dec_rc`, and the determinism canary passes. The same
regeneration picks up `Actor.cast`'s `Pid('a)` parameter from
`specs/progress/2026-12-16-actor-cast-accepts-non-pid.md`.
