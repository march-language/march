# `[P2]` `Process.run` differs between the interpreter and a compiled program

| | Interpreter (`lib/eval/eval_builtins.ml`) | Compiled (`runtime/march_runtime.c`) |
|---|---|---|
| child's stderr | the parent's own; `Process.stderr` is `""` | captured in `Process.stderr` |
| child's stdin | a closed pipe | the parent's own |
| child ended by signal n | code `-n` | code `-1` |

The doc of `Process.run` promises captured stdout and stderr, so the interpreter is
wrong about stderr. Fixing it changes programs that rely on it: Bastion 0.10's
`bastion.server` shows the app's output that way, and has to move to
`Process.run_inherit` first. stdin and the signal code have no documented
answer yet.

It is why `compile = true` in `[archive.task.NAME]` is opt-in
(`specs/progress/2026-12-29-compiled-archive-tasks.md`).
