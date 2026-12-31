# Tools' tasks, `forge doc` and `forge notebook` run in March

2026-12-30. From phases 1 and 3 of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/tasks.march` (`ForgeTasks`) ports `find_task` and `run_task`:
`forge TOOL.TASK` looks for the task in the project itself, in its `deps/TOOL`,
then among the installed tools. `forge doc` runs march_doc's task.
`forge/march/cmd_notebook.march` (`ForgeCmdNotebook`) renders a notebook, or
serves it with Scroll. The renderer stays embedded in forge, which writes it to a
file for the program. `forge help TOOL` is still OCaml.

Fixed in the OCaml code on the way:

- `forge notebook serve DIR/x.scrollmd` with no such directory ended with an
  internal error. It says that the file cannot be written.
- a broken forge.toml of a tool ended `forge TOOL.TASK` with an uncaught
  exception. It is reported like in the other commands.

Test: `forge/test/test_forge_march.ml`, "a tool's tasks, forge doc and forge
notebook run the same from both".
