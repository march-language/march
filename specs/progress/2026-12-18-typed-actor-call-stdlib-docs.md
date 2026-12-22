# Typed `Actor.call`: the stdlib's held callers, the remaining sites, the docs (plan Tasks 12–14)

Plan: `specs/plans/2026-12-17-typed-actor-call-plan.md`, PR 3. Earlier halves:
`specs/progress/2026-12-18-typed-actor-call-typecheck.md`,
`specs/progress/2026-12-18-typed-actor-call-backends.md`.

## NodeQueue (Task 12)

`Writer` kept its blocked `BlockSender` callers as closures over retained untyped reply
refs. It now keeps their typed channels in `waiters : LinearMap(Int, Reply(Bool))`, keyed
by arrival (`tail` to join, `head` to answer next).

- **Split of work.** `WriterState` and its helpers are unchanged in shape: a reply
  channel cannot be a field of a named type. Their caller line became a `WaitLine`, a
  count of unanswered callers plus the answers decided for the oldest (`owed`). Each
  handler runs its helpers, then `settle` delivers the owed answers to the channels at
  `head`. A dead connection answers every waiting caller `false`, as before.
- **Calls.** `take_evicted` and `BlockSender` use the typed calls (`TakeEvicted`,
  `Wait`). The `WriterReq` sentinel type and the handler-order constraint are gone.
- **Other modules.** They now name the writer's pid with its state spelled out,
  `Pid({ w : NodeQueue.WriterState, waiters : LinearMap(Int, Reply(Bool)), head : Int, tail : Int })`.
  March has no general type alias: `type X = Pid(...)` parses as a variant.
  `test/two_node/cert_raw_send_denied/node_b.march` was the one program outside
  the stdlib that named the old type.
- **All two-node scenarios pass** on this tree: 95, with 2 that need root
  (`partition`, `cluster_partition`) skipped.
- **Test.** `test/native/node_queue_waiters` (compiled only): three callers blocked on
  a full queue are admitted in arrival order as credit frees room, and `close` answers
  the third at once.
  - It passed against the closure version before the rewrite.
  - It fails if `settle` answers every caller `true`.

## SessionNode (Task 13)

`Endpoint` kept a one-element list of answering closures. It now keeps
`waiter : Option(Reply(List((Int, String))))`.

- **A newer ask supersedes the older.** The older is abandoned with `"superseded"`,
  and `await_outcome` asks again on any error while the endpoint is alive.
- **When the outcome is ready.** `LinkEnded` (and now `Expect`, if it is the one
  that settles) answers the waiter. A settled endpoint answers an ask at once.
- **`Party.ep`** spells the state out as above. The `EndpointReq` sentinel and the
  handler-order note are gone.
- **Test.** `test/native/session_outcome_superseded` (compiled only): the superseded
  asker is answered at once, the newer gets the outcome, and a later ask is answered
  at once.
  - The plan expected it to fail on timing before the rewrite. It could not have:
    since PR 1, the dropped closure released its retained ref, which already failed
    the older call at once with `"abandoned"`.

`git grep actor_reply_retain stdlib/` now finds nothing.

## Typechecker

`reply_misplaced` no longer looks inside a `Pid(...)` type argument
(`find_reply_ty`, `lib/typecheck/typecheck.ml`). A pid's argument names its actor's
state; a pid carries no state value, so it holds no channel. Without this, no type
could name the pid of an actor that keeps a channel in its state.

## Docs (Task 14)

- **`specs/lang/actors.md`.**
  - "Synchronous Request-Reply" is rewritten around the typed form: payloads,
    the typechecker's checks, answering later, and an "Older code" subsection.
  - The Builtins Reference has rows for `call`, `reply`, `ack` and `call_untyped` /
    `reply_untyped`.
  - The backend-parity paragraph says routing is by constructor.
- **`specs/lang/linear-types.md`** has a new "Reply Channels" section: the four ways to
  consume a channel, where one can be kept, and the `head`/`tail` `LinearMap` pattern.
- **Elsewhere.**
  - The `stdlib/actor.march` header example and the `call` / `reply` docs.
  - `docs/overload-resilience.md` and the march-lang SKILL.
- Every new example was compiled and run.

## Remaining sites (Task 14)

- **Converted to the typed form:** 24 `test/native` fixtures, the actor benchmarks
  (`bench/actor_ping`, `bench/actors/*`, `bench/interp/actor_call_storm`,
  `actor_pingpong`) and `examples/gpu_spike/async_buffers`.
  - No `.expected` changed: each fixture's output was compared with it before and
    after, in every mode its dune rule runs.
  - Three fixtures hold a call on purpose so their caller times out
    (`mailbox_backlog_counts_held`, `observe_counters`, `timer_send_after`). Their
    handler now abandons the channel after its sleep, once every caller has given up,
    since a typed channel must be used.
- **Kept untyped, to pin that path:** `actor_call_canonical`, `actor_call_timeout`,
  `actor_call_late_reply`, `proc_reclaim_kill_respawn`, and PR 1's `call_*` fixtures.
- **Benchmarks** (compiled `--opt 2`, three alternating runs against the untyped
  versions on the pre-typed compiler, load average about 14):
  - `bench/actors/call_storm`: 0.108–0.113 s typed vs 0.108–0.119 s untyped.
  - `bench/actor_ping`: 0.195–0.198 s vs 0.204–0.206 s.
  - Within noise.

## Hardening (Task 15, in part)

`--rc-trace` runs (`MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py`):

- **`typed_call_held`, `typed_call_forward`, `typed_call_abandon`:** each ends with one
  live object, `println`'s buffer, which every program has.
- **`call_died_killed`:** ends with three, the turn its killed handler was parked in.
  This is how `kill` already treats a parked handler:
  `specs/progress/2026-12-18-killed-parked-handler-leaks-turn.md`.

`bench/actor_call_abandon_storm.march` (gated) makes 10,000 typed calls from 50 callers,
each declined with `Actor.abandon`, and ends by printing `Scheduler.stat(12)`, the new
open-call count: 0 on both backends. A program holding one call reads 1 while it is held
and 0 after the reply, so the count is live, not the unknown-index 0.

ASAN+UBSan (`scripts/triage.sh --deep`, Linux container): clean on `typed_call_payload`,
`typed_call_held`, `typed_call_forward`, `typed_call_abandon`, `typed_call_panic`,
`typed_call_shared_name`, `typed_call_forward_holder_dies` and
`typed_call_forward_target_dies`.

Death sweep cost (the open-call table's scan when an actor dies), five alternating runs
each, compiled `--opt 2`, main before #1567 against this branch, load 4-7:
`bench/actors/crash_loop` 45.95-46.15 s on both (sleep-bound); `spawn_churn`
0.15-0.53 s on both, with no order between them. Within noise, so the table stays
indexed by correlation id only.

## Not done here

`share/march/` is an older committed copy of the whole stdlib, read only by an
installed layout. The plan's "delete `share/march/actor.march`" would leave the copy
half-current, so it stays as it is.
