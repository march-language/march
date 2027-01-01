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

The result is the fixpoint's table exactly. One kind of reference needs care: `hash` inside `Simd` is
`Simd.hash`, a function with no recorded capabilities, or the builtin `hash`, and the fixpoint takes
whichever is in its table at that moment. The walk follows every candidate. If at most one of them ends
up with a capability, the others add nothing and the answer is the fixpoint's. If two do, the answer
may depend on the sweep order, and `solve` runs the fixpoint (`solve_fixpoint`), as it does when `deps`
and `unknown` are wanted.

**The first version (`ce4d05d6`) never ran on a real program.** It gave up as soon as a reference had two
candidates, whatever they reached. The stdlib has six such references, so every program that loads the
stdlib ran the fixpoint, and paid for the attempt as well. The answers were right and nothing was faster. The
checks did not show it: `MARCH_CAP_MEMO_VERIFY=1` was comparing the fixpoint with itself, and the random
graphs counted a give-up as fine. It came out when a solver broken on purpose still passed.

**Checked by**

- `test/test_cap_fn_bounds.ml`: 4,000 random graphs against the fixpoint, the two-candidate shape in
  all four combinations, and a chain of 200,000 functions (the walk is iterative; the browser build has
  a small stack).
- `MARCH_CAP_MEMO_VERIFY=1` compares this solve with the fixpoint on any run, and now prints which
  solver answered (`[cap-solve] one pass`). `test/test_cap_ceiling.ml` requires that line for a program
  with the whole stdlib.
- Not a check: the types oracle. With the walk broken on purpose, the diagnostics of all 85 capability
  programs in its corpus stay the same, because they come from the on-demand solve of Check 4.

- The two solvers give the same answers on every program that typechecks among 1,285 (the accept and reject
  corpora, `test/native`, the stdlib, `bench/`), none falling back to the fixpoint. This was one run by
  hand of `MARCH_CAP_MEMO_VERIFY=1`, not a test.

**Measurement.** CPU time from `MARCH_TC_PROF=1`, median of 7 runs taken in turns, 4 cores, idle.
"Capability step" is the `cap-rows-grants` section, which also checks grants.

| | capability step before | after | whole typecheck before | after |
|---|---|---|---|---|
| forgepm, dependency layer in use | 787 ms | 263 ms | 3.72 s | 3.28 s |
| one-line program, stdlib already typechecked | 103 ms | 32 ms | 152 ms | 81 ms |
