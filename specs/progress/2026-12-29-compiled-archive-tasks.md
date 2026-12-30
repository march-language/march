# Archive tasks can run as compiled programs

`Archive_store.run_task` ran `march <task file>`: the interpreter, which checks
every module on the library path first. For Bastion and Depot that is about
136 modules and 9 to 12 s for each `forge bastion.*` command. An MCP
client that waits 10 s for its server gives up.

A task whose `[archive.task.NAME]` section says `compile = true` is now run by
`forge/lib/task_program.ml`: from `<march home>/cas/tasks-v1/<key>/program` when
that is there, else interpreted, with a compile in the background.
Measured on `forge bastion.mcp`: 0.14 s, most of it hashing the compiler for the
key.

- **The key is forge's own**, over the compiler, stdlib, runtime sources, library
  path and every `.march` file on it. `march --compile` has its own cache, but
  forge also has to remember that a task does not compile, and a program
  under its own key is never overwritten while it runs.
- **The first run is not made to wait.** A compile takes about twice as long as an
  interpreted start.
- **It is opt-in.** `Process.run` is not the same in the two modes (see
  `specs/todos/2026-12-29-process-run-differs-between-interpreter-and-compiled.md`).
  Compiled, Bastion 0.10's `bastion.server` prints nothing of the app it starts,
  because it relies on the child's stderr reaching the terminal.
- **It is OCaml** because `run_task` still is; it can move with it.

Found on the way, fixed here: `march_process_spawn_sync` read stdout into a
64 KB buffer and stderr into a 16 KB one, one after the other. It dropped what did
not fit, and could deadlock with a child that filled the stderr pipe. It now polls
both, with buffers that grow, and goes on after EINTR.

With the whole output there, `Process.run_stream` then overflowed the stack:
`Seq.from_string_lines` recursed once per line to drop the trailing empty ones.
It now drops them from the front of the reversed list, in constant stack.
`stdlib/lemmas.verified` is regenerated for the new source.

Tests: `forge/test/test_task_program.ml`, and the `long:` line of
`test/native/process_run_stream.march`.
