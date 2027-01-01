# Archive tasks with `compile = true` still run from OCaml

forge runs the task of a tool (`forge TOOL.TASK`) in March (`forge/march/tasks.march`), except one whose
`[archive.task.NAME]` section says `compile = true`. forge keeps a compiled program for those
(`forge/lib/task_program.ml`), and that has no March version. `forge/bin/main.ml` looks the task up first and runs such
a task itself.

To move it:

- The key of a kept program covers every file the compiler reads. `ForgeBuildPaths` has the library path; the digest of
  the trees needs writing.
- The first run compiles behind the task, in a process of its own session that holds none of the terminal's streams.
  `stdlib/process.march` has no way to start one. A `sh -c '... &'` keeps the process group, so Ctrl-C would stop it.
- The lookup in `main.ml` can go once the March program does this. It is there because the program's exit status is the
  task's own, so the program can't say "not me" with a status, as other commands do with 3.

`forge/test/test_task_program.ml` covers the behaviour, from the outside.
