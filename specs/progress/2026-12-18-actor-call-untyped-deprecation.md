# Deprecate the untyped call form (the release after typed `Actor.call`)

`[P2]` Typed `Actor.call` shipped with the untyped form kept as `Actor.call_untyped` /
`Actor.reply_untyped`, which `forge fix` migrated old code to
(`specs/progress/2026-12-18-typed-actor-call-backends.md`). The next release asks for the
typed form.

- `@[deprecated]` on `Actor.call_untyped` and `Actor.reply_untyped`.
- A warning, slug `reply_param_unannotated`, on an un-annotated handler parameter that is
  passed to `Actor.reply_untyped`. Its machine fix inserts `: Reply(T)`, with `T` the
  inferred type of the replied values, and renames the handler's `Actor.reply_untyped`
  calls to `Actor.reply`. Where `T` cannot be inferred (the handler replies with values of
  different types, or a value of an unresolved type), the fix is `Has_placeholders`.
  `forge fix` skips that one, and the warning says to annotate by hand.
- The callers: a second fix on `Actor.call_untyped(pid, Sentinel, t)` whose target
  handler is now typed rewrites it to `Actor.call(pid, Handler, t)`. The sentinel type is
  then unused; the existing unused-type warning reports it.
- Done when, as for the first release, `forge fix` migrates a project written against the
  untyped form with no hand edits (a case in `forge/test/test_build_check.ml` like
  `test_fix_migrates_untyped_actor_call`), except where `T` cannot be inferred, which
  that test shows as a remaining warning.
