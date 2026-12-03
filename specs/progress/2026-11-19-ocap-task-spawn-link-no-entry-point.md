# `task_spawn_link` has no checked entry point (2026-11-19)

Found by the ocap phase 4 Task 8 review (Minor 3). `task_spawn_link` is
stdlib-only since Task 8, and its `Cap_ops` row names `Task.async`, which links
nothing (`Cap_ops.rename_differs` says so, and the `stdlib_internal` hint now
carries that reason). User code has no way left to spawn a linked task. The
builtin is interpreter-only (the compiled task runtime has no task/actor link,
`lib/tir/lower_expr.ml`), which limits the impact.

What to do: add `Task.async_link(f)` checking `IO.Spawn` like `Task.async_steal`
and `Task.async_cancellable`, point the row at it and drop its `rename_differs`
entry; or, if linking is not wanted, say in the row's hint that there is no
replacement.

## Done (2026-12-02): no replacement, said so

Chose the todo's second option. `task_spawn_link` is interpreter-only: `lib/tir/lower_expr.ml`
rejects it at compile time, the JS target has no tasks, and the interpreter's link runs the
thunk eagerly. A public `Task.async_link` would be an API that two of three backends reject,
so the row has no entry point instead (`("task_spawn_link", c [])`) and
`Cap_ops.no_entry_point` gives the gate's hint:

```
`task_spawn_link` is internal to the standard library; there is no replacement: only the
interpreter links a task to an actor, and the compiled and JavaScript task runtimes have no
link; use `Task.async` and watch the actor with `monitor` or `is_alive`.
```

Its `rename_differs` row is gone. There was no authority hole here: the builtin was already
stdlib-only and no stdlib function calls it. `test/test_stdlib_only.ml` asserts the hint and
that it no longer reads "use `Task.async`", and that every gated row with no entry point is
in `no_entry_point` (and the reverse). Red on main: the gate test failed (at the
`actor_register` assertion that precedes it in the same case). If linking is wanted later it
needs a compiled task/actor link first.
