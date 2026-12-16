`[P3]` Compiled, `task_cancel_by_id` on a task that has not started yet is a no-op

Found 2026-11-22 while fixing
`specs/progress/2026-11-19-compiled-precancelled-spawn-await-hangs.md`.

`test/stdlib/test_task.march` passes interpreted (its only runner, the dune rule), but built with
`march --compile --test` 7 of its 24 cases fail: "cancelling a completed task makes await return
Err", the `Task.race` loser cases, the `Task.any` cases and `all_settled`. Each spawns tasks and
calls `task_cancel_by_id` on one right away, expecting `Err("cancelled")`, and gets `Ok(v)`.

The interpreter runs a task to completion at spawn, so a later `task_cancel_by_id` always finds
it finished and marks it cancelled. Compiled, `march_task_cancel_by_id` (`runtime/march_runtime.c`)
returns without doing anything while `task[2]` (the pid the trampoline records when it first
runs) is still 0, so a task cancelled before it was dispatched runs and completes normally.

Decide the intended semantics (cancel-before-start should at least make the task complete as
cancelled, as a pre-cancelled token now does), then make the file pass compiled and run it
compiled in CI.

## A cancel that lands while the task is running is lost too (added 2026-11-23, from source)

`march_task_cancel_by_id` stores `MARCH_TASK_CANCELLED` in `task[3]` and flips the proc to dead
only by compare-exchange from runnable or running; its own comment says a running proc's next
yield overwrites that, and a runnable one runs to completion. When the closure then returns,
`march_thunk_trampoline` stores the tagged result into `task[3]` (the `if (!cancelled)` branch,
runtime/march_runtime.c about line 9713), because its local `cancelled` flag is set only for a
pre-cancelled token or a drain-deadline unwind. The await then sees an ordinary result. The
interpreter reports the task as cancelled.

So the semantics decision covers three cases, not one: cancel before start, cancel while
running, cancel after completion. A fix that makes `task[2]` an atomic state word should have the
trampoline check it again before the result store.

## Decision (2026-11-23, owner)

Cancel before start and cancel while running both complete the task as cancelled, as the
interpreter does. A task cancelled while running and not at a cancellation point runs to the end;
its result is released and the await reports cancelled. A cancel after completion does nothing.
Make the task's state word atomic, with a cancel-requested value that the trampoline checks before
running the closure and again before the result store. Then run `test/stdlib/test_task.march`
compiled in CI.

## Fixed 2026-12-15 (as the owner decided)

**Runtime** (`runtime/march_runtime.c`). Task word 2 is now an atomic state
word: bit 0 "pid recorded" (pid in bits 3..), bit 1 "cancel requested",
bit 2 "completed".

- `march_task_cancel_by_id` sets "cancel requested" with one CAS, and only if
  "completed" is not set yet. It no longer writes the result word (word 3),
  which was the store the trampoline overwrote. If the pid is recorded it
  still flips a runnable or running proc to dead, as before.
- `march_thunk_trampoline` records its pid with a `fetch_or` and checks the
  old value: a cancel before the task first ran means the closure is never
  applied (released, as for a pre-cancelled token). After the closure
  returns it stores the result as before, then sets "completed" with a
  second `fetch_or`, before the done flag.
- Readers (`task_result_ok`, `march_task_await_value`) answer cancelled when
  the result word holds the sentinel OR "cancel requested" is set
  (`task_finished_cancelled`). That bit is final once the done flag is
  seen. A task cancelled while running keeps its result in word 3, so the
  Task destructor releases it (before, a cancelled finished task leaked its
  result).

**Interpreter** (`lib/eval/eval.ml`). It still runs a task at spawn. A
cancel now does nothing once an await or poll has answered the task's
result (`te_observed`); before that the program cannot tell the eager run
from a task still running, so the cancel completes it as cancelled. This
matches the compiled rule.

**Tests.**
- `test/stdlib/test_task.march` now also runs compiled (`test/dune`,
  `stdlib_test_task_bin`). Its cancel tests cancel a task that sleeps 200 ms
  first (`slow`), so the cancel always lands before completion; the old
  tests raced a task that returned at once, and under the new rule that
  race decides the answer. 24/24 pass interpreted and in 5 of 5 compiled
  runs; with the old runtime the compiled build fails 7.
- `test/test_codegen.ml` `task_poll` pinned the old rule (await, then
  cancel, then expect `Err`). It now expects the result to stay `Ok(7)`,
  interpreted and compiled.
- The rule is stated in `specs/lang/surface-syntax.md`.
