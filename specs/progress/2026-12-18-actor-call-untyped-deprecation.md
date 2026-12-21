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

## Fixed (2026-12-21)

- `@[deprecated]` on `Actor.call_untyped` and `Actor.reply_untyped` (stdlib/actor.march),
  and the same `deprecated` warning on their builtins `actor_call_untyped` /
  `actor_reply_untyped` from user code ([warn_untyped_builtin], lib/typecheck/typecheck.ml).
- `reply_param_unannotated` (warning, ACTOR; explain page
  `specs/lang/errors/reply_param_unannotated.md`), reported by
  [check_untyped_call_form] once the module is solved. Its fix annotates the channel
  `Reply(T)`, renames the handler's replies to `Actor.reply` / `actor_reply`, and
  rewrites the handler's calls in the same file (so a `Bump(0)` sentinel, which stops
  checking once `Bump` is a call constructor, moves with it). It is `Has_placeholders`,
  with the reason in the message, when the replies' types differ or are not known, when
  the handler does not answer exactly once on every path (a syntactic count over
  blocks, `if` and `match`; a `Reply(T)` is linear, so annotating such a handler would
  not check), or when the channel is kept with `actor_reply_retain`.
- The callers: a call `Actor.call_untyped(pid, Sentinel, t)` whose handler is typed gets,
  on its `deprecated` warning, the fix to `Actor.call(pid, Handler, t)`. The actor is
  the one whose state type is the pid's (or whose message the sentinel is); the handler
  is the one at the sentinel's index in its type ([variant_ctor_order]).
- `forge fix` in a project now runs another pass when a pass applied a fix of one of
  the migration's codes (`chaining_codes` in forge/lib/cmd_fix.ml), until a pass applies
  nothing (at most `max_passes`), since the migration is a chain: old code is renamed to
  the untyped form, the handler is typed, the cross-file calls follow, and then the
  callers' use of the error as text (`call_failure_string`). Any other pass is the last,
  so fixing a project is still one compiler run when no fix can lead to another
  (`test_fix_project_one_compiler_run`).
- Fix verification (bin/fix_verify.ml), three changes the chain needed:
  - a `call_failure_string` diagnostic a fix brings in, carrying a machine fix of its
    own, is excused (it is the next step, not a regression); and `deprecated` /
    `reply_param_unannotated` are excused for the first-release renames
    (`call_not_a_request`, `reply_untyped_rename`), which move code to the now
    deprecated form;
  - a fix in a file other than the entry is also checked in the entry's program. It
    used to be checked only in its own file's program, which may not load the entry, so
    a handler fix that changed what a function returns could break a caller in the
    entry unseen;
  - every file's fixes are first tried together in the entry's program, so fixes in two
    files that need each other (a typed handler and its typed call) still land.
- `forge/test/test_build_check.ml`: `test_fix_migrates_deprecated_call_form` migrates
  an untyped project in one run with no hand edits, the program printing what it printed
  before; `Peek`, which answers values of two types, is left with its warnings.
  `test_fix_migrates_untyped_actor_call` (the first release's) now ends with `Get`
  typed and the rest untyped, still checking and printing the same: its `show` helper
  takes the results of several calls, so typing some of them would hand it two error
  types, and verification leaves them.
- Golden cases `test/errors/reply_param_unannotated_{1..4}`.

Not done, with reasons:

- "The sentinel type is then unused; the existing unused-type warning reports it":
  there is no unused-type warning, so nothing reports it. The docs say to delete it by
  hand.
- A helper that takes a call's `Result` (`fn show(r)` with `"..." ++ e` in it) is not
  rewritten by `call_failure_string`: the mismatch is reported at the call, not at the
  `++`. Its calls stay untyped where typing them would leave the program broken.
- The interpreter does not answer an untyped call whose sentinel is the handler's own
  constructor applied to a placeholder (`actor_call_untyped(pid, Bump(0), t)`): it times
  out where a compiled build answers. Seen while building the forge test; not changed
  here, since the migration rewrites that shape to `actor_call(pid, Bump, t)`.
