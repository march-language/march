# A handler killed while parked leaves its turn's objects live

`[P3]` Found by the typed `Actor.call` hardening pass (plan
`specs/plans/2026-12-17-typed-actor-call-plan.md`, Task 15). `test/native/call_died_killed`
built with `--rc-trace` and run with `MARCH_TRACE_GC=1` ends with three objects live
(`scripts/gc-trace-report.py trace/gc`):

- the call message the killed handler was running (`march_main#28:march_actor_call`);
- an object the handler allocated before it parked (`Stuck_dispatch#4:march_alloc`);
- `println`'s one-time buffer, live in every program (the baseline).

The handler is parked in `receive()` when `kill` arrives. Its green thread is never
resumed, so nothing releases what that turn held: the message, its bindings, and what it
had built. The caller is answered correctly (`Err("actor died")`, the open-call table);
only memory is lost, once per killed parked handler.

The typed call fixtures that end normally (`typed_call_held`, `typed_call_forward`,
`typed_call_abandon`) leave only the baseline object, so this is about `kill`, not about
calls. A handler parked in `Actor.call`, `receive` or `sleep_ms` has the same shape.

Done when: killing a parked handler releases its turn's references (the message at
least; its stack frames' bindings if the scheduler can unwind them), and
`call_died_killed` under `--rc-trace` ends with only the baseline object live.

## Investigated 2026-12-20: left open, needs a design

Re-run on this tree (`--rc-trace`, `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py`): the
same three live objects. The `march_main#28:march_actor_call` one is the 32-byte reply-ref
(`reply_ref_new`), not the call message: the 24-byte call message is freed by the
dispatch arm (`Stuck_dispatch#3:march_decrc_freed`) right after it binds `reply_to`. So what
leaks is the handler's own bindings: the reply-ref in `reply_to` and what the body had
allocated (`Stuck_dispatch#4`).

Correction to the text above: the parked handler IS resumed. `kill` runs
`do_actor_death`, which calls `march_sched_request_stop` on the actor's green thread; the
parked `receive()` (`march_actor_recv`) wakes with `MARCH_RECV_NO_MSG` and `_longjmp`s to the
loop's `stop_jmp` (`actor_green_thread`, `stopped_in_handler = 1`). The longjmp skips every
compiled frame of the turn, and compiled March has no unwind tables or landing pads, so
nothing runs their drops. `stopped_in_handler` already treats the state fields the same way
(moved into the frame, so not released), which is why the `stopped` path cannot release them.

Why no small fix:

- The message itself is already released; there is no "current message" left to free.
- Releasing the open calls this actor holds (the open-call table knows them) at that
  longjmp would free the reply-ref here, but holding is not owning: a handler can hand a
  reply-ref to a task or a closure (still held by the actor), or keep a second reference
  (`actor_reply_retain`), and an unconditional `march_decrc` there turns this leak into a
  use-after-free.
- Everything else the turn allocated is reachable only from the skipped frames.

Options, each more than a day:

1. Unwinding: give compiled handler code cleanup landing pads (LLVM `invoke`/`landingpad`
   with a personality, or a March-level cleanup chain the stop trap walks) so a stop runs
   each frame's pending drops. Also fixes the same leak for a panic caught by
   `__try_call_val` and for a supervised crash.
2. Turn-scoped ownership: record, per green thread, the heap values a handler turn owns
   (its parameters and state fields at entry) and release those on a stop, accepting that
   locals allocated later still leak.
3. Never longjmp out of a parked handler on `kill`: return a value that makes the handler
   finish its turn (unsound for user code that does not expect it; rejected for that
   reason).

## Decision 2026-12-20: option 1 (unwinding: cleanup landing pads or a cleanup chain the stop trap walks), scheduled as its own project.

Options 2 and 3 are not pursued. Not implemented yet; this todo stays open until the
unwinding project lands.

## Prototype 2026-12-22: works, off by default, waiting on a decision

`MARCH_UNWIND=stop` closes this leak: `call_died_killed` ends with only the baseline object
live. `MARCH_UNWIND=all` also covers caught panics and supervised crashes, but it grows an actor
program's own code by 10 to 21 percent, past the 5 percent limit set for this work. Numbers,
gaps and the recommendation (`stop` on by default) are in
`specs/plans/2026-12-22-handler-unwind-plan.md`, "Prototype results".

Correction: a handler parked in `Actor.call` or `sleep_ms` does not have this shape. Killed there,
it runs to its end. Checked without pads: only the baseline object is live after both.

## Fixed 2026-12-22

`MARCH_UNWIND=stop` is the default. A kill of a handler parked in `receive()` runs each skipped
frame's releases through cleanup pads (`lib/tir/unwind.ml`, `march_unwind_jump` in
`runtime/march_runtime.c`). `call_died_killed` under `--rc-trace` ends with only the baseline
object live. `MARCH_UNWIND=off` restores the old behaviour; `all` adds caught panics and
supervised crashes and stays opt-in for its size.

The prototype released some values twice, which the bundled allocator hid. The fix, the tests and
what still leaks are in `specs/plans/2026-12-22-handler-unwind-plan.md`, "Shipped". Tests:
`test/native/kill_shapes`, `kill_replies`, `handler_unwind`, `test/hcr_kill_parked`, and the
unwind sweeps in `specs/lang/golden/sanitize.sh`.

Filed on the way: `2026-12-22-unit-lambda-param-released.md`,
`2026-12-22-restarted-child-record-leaks.md`, `2026-12-22-payload-atom-release-leaks-payload.md`.
