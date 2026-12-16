# Interpreter: a nested supervisor had no children (2026-12-16)

From `specs/todos/2026-11-24-ocap-mock-follow-ups.md` (last bullet; the rest stays open).

`Top` supervises `Mid` supervises `Leaf`. Under the interpreter `Mid` existed but `Leaf` did
not, and `Mid`'s `l` field kept its `init` value 0, so
`test/cap_mock/cap_mock_supervised_nested.march` printed nothing. Nothing to do with `mock`.

Cause: only `spawn(A)` itself (`ESpawn` in `lib/eval/eval.ml`) ran an actor's `supervise`
block. A supervisor that is a child was created by code that evaluates its `init` and stops:
the child loop in `ESpawn`, `Eval_runtime.spawn_child_actor` (every restart path), and
`spawn_from_spec`.

Fix: `Eval_runtime.start_supervised_children pid` spawns the children of `pid`'s `supervise`
block through `spawn_child_actor` (under the supervisor's own authority, evaluating each
child's init arguments in the supervisor's init scope) and writes their pids into its state.
`spawn_child_actor` calls it on the child it just made, so it recurses to any depth and runs
again on every restart; the two hand-rolled creation sites in `eval.ml` call it too.

Tests:
- `test/dune` now also runs `cap_mock_supervised_nested.march` under the interpreter and diffs
  it against the same `.expected` as the compiled run (empty output before the fix).
- `run_stdlib`, "supervision phase2 / nested supervisor starts its children": the Leaf exists
  and is alive, and a restarted Mid gets a new live Leaf.

Not changed: when a supervisor dies, the interpreter still leaves its old children alive and
unsupervised (the replacement supervisor gets new ones). Not checked against the compiled
runtime here.
