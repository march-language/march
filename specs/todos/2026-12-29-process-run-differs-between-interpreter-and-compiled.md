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
