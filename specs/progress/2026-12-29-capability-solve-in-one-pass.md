**The end-of-check capability solve walks the program once**

Every typecheck ends by working out which capabilities each function reaches, over the whole
program (`fn_capability_rows_tbl`, `lib/typecheck/typecheck_caps.ml`). On forgepm that is 13,493
functions and it took about 0.60 s of a 3.85 s typecheck. 11,887 of the functions belong to the
stdlib and the dependencies (`specs/plans/audits/2026-12-29-interface-cutoff.md`).

**First idea, not built:** keep the dependencies' answers in the typecheck layer and solve only the
project's functions. The answers are not fixed by the dependencies alone:

- an interface method's dispatch node gets a reference for every `impl`, so a project's `impl` changes
  what a dependency's generic code reaches;
- a name in a dependency that resolves to nothing there is also looked up through the entry module's
  imports (`Cap_rows.resolve_ref ~mods`).

forgepm has no impls, so the experiment that found this could not have shown the first one.

**What it does instead.** Resolving all 36,270 references once takes about 90 ms. The time went into
repetition: the solver swept all functions until nothing changed and resolved every reference again
on each sweep. `Cap_rows.solve_caps_once` resolves each reference once and walks the graph once, one
strongly connected component at a time. Nothing is stored, so nothing can go stale, and a program
without dependencies gains too.

The result is the fixpoint's table exactly. When a reference resolves to a function with no recorded
capabilities and would resolve to another function without it, the fixpoint's answer depends on its
sweep order; `solve` then runs the fixpoint (`solve_fixpoint`), as it does when `deps` and `unknown`
are wanted.

**Checked by**

- `test/test_cap_fn_bounds.ml`: 4,000 random graphs against the fixpoint, and a chain of 200,000
  functions (the walk is iterative; the browser build has a small stack). Dropping the
  component link makes the first one fail.
- `MARCH_CAP_MEMO_VERIFY=1` now also compares this solve with the fixpoint, on any run.

**First measurement.** One forgepm typecheck without the dependency layer: the capability step went from
about 1,380 ms to about 320 ms. Repeated before-and-after timings with the layer are still to be taken.
