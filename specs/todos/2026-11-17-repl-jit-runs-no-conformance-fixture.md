# The REPL's JIT engine cannot run the run-time authority conformance fixtures

Logged 2026-11-17 by ocap phase 4, Task 7 (specs/plans/2026-11-15-ocap-p4-runtime-plan.md).

`test/run_cap_conformance.ml`'s `repl` mode runs `march repl --grant G <fixture>` with
`main`'s body typed at the prompt under `MARCH_REPL_INTERP=1`, the interpreter engine. The
default engine, the JIT, cannot run a single fixture, for reasons that predate ocap phase 4
(each reproduced on main @ d06fb7f64 as well):

- ~~**A preloaded file's fns are not compiled.**~~ Fixed 2026-12-12: the preload compiles
  each top-level fn into the JIT as a prompt `fn` is (`Repl.jit_register_fn`;
  specs/progress/2026-12-12-repl-jit-preloaded-fns-compiled.md).
- ~~**A `mod` typed at the prompt**~~ and ~~**`let y = one()`**~~ already worked on main
  by 2026-12-12 (`Foo.twice(4)` gives `= 8`, `y` gives `= 1`).
- ~~**`use Mod.*` / `use Mod.{f}` at the prompt**~~ and ~~**a polymorphic fn declared at the
  prompt**~~: fixed 2026-12-12
  (specs/progress/2026-12-12-repl-jit-prompt-use-and-generic-fns.md).

**What still blocks dropping `MARCH_REPL_INTERP=1`** (measured 2026-12-12 by removing it
from `test/run_cap_conformance.ml`): 28 fixtures fail in `repl` mode on the JIT, all in the
capture/frame area of specs/todos/2026-11-16-ocap-p4-capture-gaps.md, none in the other
modes.

- **11 crash the REPL (exit 139):** capture_inside_called_outside, capture_named_fn_value,
  capture_partial_application, capture_stored_in_record_list_vault, grant_task_inherits,
  listen_refused, nested_grant_value, panic_caught_restores_authority,
  restrict_closure_inside_called_outside, restrict_module_level_closure_captures_nothing,
  restrict_panic_caught_restores.
- **17 give wrong output**, mostly a function value judged under the frame it is called
  in, not the one it was made in (capture_outside_called_inside: "handed in" is refused by
  `run_inside`'s needs): capture_outside_called_inside, grant_callback_keeps_caller_authority,
  grant_callback_reentry, grant_impl_dispatch, grant_module_level_closure,
  grant_named_fn_value, grant_panic_caught_restores, nested_grant_module_let,
  registry_fn_scope_refused, registry_refused, restrict_closure_outside_called_inside,
  restrict_local_fn_brought_in, restrict_named_fn_value_inside, restrict_task_inherits,
  restrict_unit_admits_nothing, task_inherits_capture, toplevel_closure_runs_under_caller.

Known limit of the generic-fn fix: redefining a generic prompt fn keeps the instances
already compiled for the old body (they are reused by name), so a type used before the
redefinition still runs the old body.

Repro (each `| march` reads stdin as a REPL session):

```
printf 'mod Foo do\n  fn twice(x : Int) : Int do x * 2 end\nend\nFoo.twice(4)\n' | march
printf 'fn one() : Int do 1 end\nlet y = one()\ny\n' | march
```

What to do: fix the 28 fixtures above, then drop `MARCH_REPL_INTERP=1` from the conformance runner's `repl` mode, so the REPL's C
launch (`launch_repl_authority`'s JIT half) and the JIT capture items of
specs/todos/2026-11-16-ocap-p4-capture-gaps.md are pinned too.

## Re-measured 2026-12-16: 29 fail, and most are not capture bugs

On e591fe34f the JIT engine passes 52, skips 18 and fails 29: the 28 above plus
`grant_default_method`. So "cannot run a single fixture" is stale. "All in the capture/frame area"
is wrong: about seven are blocked purely by the capture gap. The rest are general REPL JIT defects:

- A cross-fragment call of a fn that returns a fn is emitted as a void call
  (`fn mk() do fn p -> p ++ "!" end`, `let f = mk()`, `f("a")` faults at `addr=0x11`).
- A zero-arg fn crashes on its second call (`fn z() do 1 end`, `z()`, `z()`).
- A preloaded file's top-level `let`, `type`, `impl` and `actor` are not registered with the JIT.
- A destructuring `let (a, f) = …` at the prompt binds in the interpreter only.
- A prior module's fn used as a value gets a wrapper with no `declare`.

Fixture-by-fixture groups and the PR order: specs/plans/2026-12-16-large-unblocked-bugs-plan.md,
section 5.
