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
