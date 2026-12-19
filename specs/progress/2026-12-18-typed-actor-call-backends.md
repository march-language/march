# Typed `Actor.call`: both backends, forwarded channels, migration (plan Tasks 8–11)

Design: `specs/2026-12-15-typed-actor-call-design.md`. Plan:
`specs/plans/2026-12-17-typed-actor-call-plan.md`. The typechecker half is
`specs/progress/2026-12-18-typed-actor-call-typecheck.md`.

## Interpreter (Task 8)

- `actor_call` and `actor_call_untyped` share `actor_call_impl ~typed` in
  `lib/eval/eval_builtins.ml`.
- The typed form routes by the constructor's name; a `<Actor>_Msg.` prefix must
  name the receiving actor. It enqueues the reply id followed by the payload.
- `move_reply_holders` (`lib/eval/eval_runtime.ml`, called from `mailbox_enqueue`)
  makes the receiving actor the holder of each open call whose channel is an
  argument that the receiving handler declares `Reply(T)`.

## Compiled (Tasks 9 and 10)

- **Lowering.**
  - `Actor.Reply(a)` lowers to `TCon ("Actor.Reply", _)`, an opaque counted pointer
    (the runtime's reply-ref). A bare `Reply` means the same unless a user type of
    that name is in scope.
  - `Actor.Request(m, _)` lowers to `m`, the actor's `_Msg`.
- **Call constructor.** A call constructor (`Lower_state.is_call_request`) is
  allocated with a leading slot, holding 0. The dispatch arm binds the handler's
  `reply_to` from field 0, as it does for an untyped call.
- **`march_actor_call_req`** (`runtime/march_runtime.c`, the `actor_call` builtin):
  - stores a fresh reply-ref in field 0;
  - sends the program's cell unchanged, already tagged with its global tag.
  - `actor_call_send` is the send half it shares with `march_actor_call` (untyped),
    which still builds its own one-field message from the sentinel's tag.
  - Under `MARCH_RC_CHECKS` it aborts if the request is shared.
- **Reply slots** (Task 10). At each actor alloc, the codegen calls
  `march_register_reply_slots(tag, mask)` for each handler with a `Reply(T)`
  parameter past the first.
  - `march_send`: `reply_slots_moved` moves each open call in those fields to the
    target before the send. If the target is dead or draining, it fails the call
    with `"actor died"`.
  - `call_msg_lost` (a message dropped unread): `reply_slots_lost` fails the call
    and releases the channel, which the shallow free would leak.
- **HCR runtime ABI 7** (`lib/tir/hcr_abi.ml`, `march-hcr-v7`): a patch built by
  this compiler calls the new entry points.

## Tests

- `test/native/typed_call_*`:
  - `payload` and `shared_name` (routing), `held` (stored in state), `abandon`,
    `forward` and `panic`: both backends.
  - `forward_holder_dies` and `forward_target_dies`: compiled only, because the
    interpreter runs a handler to completion.
  - The two `forward_*_dies` fixtures fail with registration disabled (a timeout, and
    `actor died`), so they test the reply slots.
- `scripts/triage.sh --deep` on `typed_call_payload`, `held` and `forward`: every
  optional-pass switch matches; ASAN+UBSan clean.
- An RC trace of `typed_call_payload`: no call object is live at exit.
- `test/snapshots/src/typed_call.march`:
  - The goldens show the two-field allocation and the dispatch binding.
  - It binds the reply's result as `Unit` to avoid a pre-existing nondeterminism
    (`specs/todos/2026-12-18-actor-reply-statement-result-unbound.md`).
- Four placeholder-payload sites became typed calls: `idle_worker_leak_probe`,
  `pid_registry_bounded`, `pooled_actor_http` and `cap_mock_actor_many`. None
  changed its output. The `test_codegen` one stays untyped: it pins the untyped
  path's own-constructor tag handling.

## Migration by `forge fix` (Task 11)

`test_fix_migrates_untyped_actor_call` in `forge/test/test_build_check.ml` writes a
project against the untyped API, covering:

- a sentinel call (`Actor.call` and `actor_call`);
- the handler's own constructor with a placeholder;
- a reply on one branch only;
- a channel kept in a closure through `actor_reply_retain`.

One `forge fix` must leave only `call_untyped` / `reply_untyped` renames, a clean
`march --check`, the output the pre-typed compiler's build printed (`1 6 0 60`), and a
no-op second run. Two typechecker changes made that hold:

- `call_not_a_request` offers its fix for the placeholder shape
  (`untyped_call_shape`).
- `reply_untyped_rename` renames every reply on a Reply-typed variable in the
  handler, aliases included. A Reply-typed `linear_generic_param` in the handler is
  folded into it (`untyped_reply_handlers`, read by
  `check_linear_instantiations`).

The placeholder shape never delivered a payload on the untyped compiled path: the
runtime rebuilt the message from its tag. Only payload-free handlers such as
`Checkout(0)` ever worked that way, and those are what the migration keeps working.
