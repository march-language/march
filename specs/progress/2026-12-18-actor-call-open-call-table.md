# Open-call table: a call that cannot be answered fails at once (compiled)

Task 2 of `specs/plans/2026-12-17-typed-actor-call-plan.md` (PR 1).

`runtime/march_runtime.c`, section "Open calls": the runtime keeps
`corr -> (caller pid, holder pid, tracked)` for every `Actor.call` and
`Actor.inspect_state` in flight. A reply or a timeout closes the entry; a
loss fails it, which sends the caller a `MARCH_CALL_ERR_TAG` (`0x00CA11EE`)
envelope that `actor_call_wait` returns as `Err(<reason>)`.

- Reply-refs have their own negative tag, `MARCH_REPLY_REF_TAG` (-13), so their last
  release reaches `march_run_resource_dtor_slow`. A ref freed while its call is open
  fails it with `"abandoned"`. The corr in field 1 is now tagged.
- A queued call message is recorded by address (`call_msgs`) from the send until it
  reaches a handler (`call_msg_received`, in the actor loop and in `receive()`).
  `march_actor_msg_dispose` fails the call a dropped message carries, and releases its
  ref, which the shallow free used to leak.
- `march_actor_reply` sends only while the call is open, so a second reply, or a reply
  after a timeout, is dropped by the replier.
- `march_actor_reply_retain` untracks the call, for the Task 4 death sweep.
- `march_actor_call` now checks the send result: if the target died between the
  liveness test and the send, it returns `"actor not alive"` and frees the message.

## Deviation from the plan

The plan flagged a call message with a bit in the header's `pad` word. That word is not
free: compiled constructor cells store their type id there (`Llvm_ctx.type_id_of_name`).
So the message is recorded by address instead, and its mark is removed when a handler
receives it, before any FBIP reuse could recycle the cell.

## Fixtures

New, compiled only: `call_abandoned_untyped`, `call_dropped_by_mailbox_limit`.

Four existing fixtures used a handler that never replies as a stand-in for a slow call:
`actor_call_timeout`, `timer_send_after`, `mailbox_backlog_counts_held`, `observe_counters`.
Their handlers now sleep while holding the call, since dropping it answers at once.
