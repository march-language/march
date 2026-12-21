# Remove the untyped call form (two releases after typed `Actor.call`)

`[P3]` After `specs/todos/2026-12-18-actor-call-untyped-deprecation.md` has shipped for a
release, the warning `reply_param_unannotated` becomes an error, and the untyped
machinery goes:

- the builtins `actor_call_untyped`, `actor_reply_untyped` and `actor_reply_retain`, and
  `Actor.call_untyped` / `Actor.reply_untyped` in `stdlib/actor.march`;
- the runtime's untyped call path: `march_actor_call` (it builds its own message from the
  sentinel's tag) and the per-actor call-tag table, `march_actor_set_call_tags`
  (`runtime/march_runtime.c`), with the codegen that stamps it at actor allocation
  (`lib/tir/llvm_emit_alloc.ml`, the `march_actor_set_call_tags` emit);
- the interpreter's positional routing (`lib/eval/eval_builtins.ml`, the `~typed:false`
  branch of `actor_call_impl`);
- `call_not_a_request`'s and `reply_untyped_rename`'s `forge fix` renames, which would
  then point at names that no longer exist, and the fixtures pinning the untyped path
  (`test/native/actor_call_canonical`, `actor_call_timeout`, `actor_call_late_reply`,
  `proc_reclaim_kill_respawn`, `call_abandoned_untyped`, the untyped `call_*`): convert
  them to the typed form or delete them where a typed fixture covers the same path.

This is an HCR runtime ABI change (entry points removed).

Decision 2026-12-20: removal ships the release after the deprecation.
