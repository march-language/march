# `[P2]` `Process.run` differs between the interpreter and a compiled program

| | Interpreter (`lib/eval/eval_builtins.ml`) | Compiled (`runtime/march_runtime.c`) |
|---|---|---|
| child's stdin | a closed pipe | the parent's own |
| child ended by signal n | code `-n` | code `-1` |

Neither has a documented answer yet. Sharing stdin is the risky one: a child
that reads it takes input meant for the program, which breaks a program that
speaks a protocol on stdin.

It is one reason why `compile = true` in `[archive.task.NAME]` is opt-in
(`specs/progress/2026-12-29-compiled-archive-tasks.md`).

## Fixed (2026-12-31)

Both now do the same, and `Process.run`'s documentation says it:

- The child's stdin is empty (`/dev/null` when compiled), so it cannot take the program's input.
- A child ended by signal n gives code 128 + n, as a shell does. `Process.wait_proc` gives the same.

Tests: `test/native/process_run_stdin_and_signals.march`, compiled and interpreted, and a
case in `test/stdlib/test_process.march`.
