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

## `Actor.abandon` (Task 3)

`march_actor_abandon(ref, reason)` fails the call with `"abandoned: " ++ reason`, then
releases both arguments. It is the builtin `actor_abandon`, wrapped as `Actor.abandon` in
`stdlib/actor.march`. The interpreter got an open-call table as well (`open_calls`,
`call_failures` in `lib/eval/eval_runtime.ml`). `actor_call` opens an entry and returns the
recorded failure, if there is one, before its other checks. `actor_reply` drops a reply to
a call that is no longer open, and `actor_reply_retain` untracks the call.

## `Err("actor died")` (Task 4)

- **Death sweep.** `sched_reap_dead` calls `march_open_calls_actor_died(p->pid)` first,
  before `registry_remove` frees the pid for reuse (pids are registry slot indices) and
  before the mailbox drain. It fails every tracked call the proc held with
  `"actor died"`, and closes every call the proc itself was waiting on, so that a late
  answer cannot reach a process that reused the pid. `test_scheduler_runner` gets a
  weak no-op.
- **Teardown flag.** `tl_dying_actor_pid` covers two places: the release of the state
  at the actor loop's `stopped:` block, and the crash trap's unwind and
  `do_actor_death`. A reply-ref that actor held, freed under the flag, reports
  `"actor died"`.
- **Message popped after the actor died.** A call message the actor loop receives
  after its actor died is failed with `"actor died"`.
- **Interpreter.** `crash_actor_with_reason` calls `open_calls_actor_died`.

Two fixture lessons:

- `sleep_ms` inside a handler holds the scheduler thread, so a task meant to kill the
  actor meanwhile may not run until the handler returns. A fixture that needs the
  handler parked waits in `receive()`.
- Perceus releases a value a handler never uses at once. A handler that panics without
  touching its channel has already dropped it, so the caller sees `"abandoned"`.
  `call_died_supervised_panic` panics inside `Actor.reply(r, panic(...))`, which keeps
  the channel alive across the panic.

Fixtures: `call_abandon_reason` (both backends); `call_died_killed`, `call_died_queued`
and `call_died_held_in_state` (compiled only); `call_died_in_pass` and
`call_died_supervised_panic` (both backends).
