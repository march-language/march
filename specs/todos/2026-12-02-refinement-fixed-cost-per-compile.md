# Refinement checking costs ~0.7 s per compile even for a 6-line program

**Filed:** 2026-12-02. Step S1 of `specs/plans/precompiled-stdlib-plan.md`; measured in
`specs/plans/incremental-codegen-cas-baseline-4.md` §9.

With z3 4.16.0 on `MARCH_Z3`, `Refine_check.check_module` in the `--compile` path takes
0.65–0.73 s on a hello-world program and ~0.7 s on `examples/topology_app` (warm caches, stdlib
bodies already skipped via `refine_skip_stdlib_bodies`). So it is a fixed cost, not user code:
probably stdlib contract/axiom encoding or solver start-up. Profile it (`perf` with a frame-pointer
OCaml switch, or finer `--timings` stamps inside `Refine_check`), find what the time is spent on,
and fix or file it. A fixed cost of this size matters most to small programs, which a
precompiled stdlib barely helps.

## Findings (2026-12-03, profiled; not fixed)

Measured with **z3 4.16.0** (`/opt/homebrew/bin/z3`, the one on `PATH`; `MARCH_Z3` unset), on
the hello-world program (`mod Hello do needs IO.Console … println("hello") end`), compiled with
`--compile --timings` from one project directory, with a one-comment edit before each run so the
source CAS misses. `--timings` now stamps `infer`, `refine`, `div-overflow` and `panic-surface`
in `bin/main.ml`, so this split can be reproduced without patching the compiler.

**z3 is not the fixed cost.** With a warm VC cache (`<cwd>/.march/cas`), a recompile sends z3
**zero** queries (`MARCH_REFINE_Z3_LOG` stays empty), yet `infer → refine` still takes
0.40 s. The first compile in a **fresh** project directory is different: it sends 205 queries
(160 `sat`, 45 `unsat`, e.g. stdlib `port` range checks) and costs ~0.8 s. That cold cost is per
project directory, because the VC cache lives under the cwd, not `HOME`.

**Warm 0.40 s, split with temporary stamps inside `Refine_check.check_module_pass`** (interleaved
runs within ±3 ms of each other; the stamps were removed after measuring):

| Segment of `check_module_pass` | ms |
|---|---|
| `Refine_reflect.install` (reflection §3: R1–R11 verdicts and logic symbols for every unit) | 146 |
| `Refine_term.analyze` (termination graph, forced by `diverges_conflicts`) | 95 |
| main walk (`term_plan` → decl visit) | 48 |
| lemma / IH gates (`gate_unverified_posts_ih` … `lemma_defs`) | 36 |
| `collect_all_defs`, `collect_param_tables`, `compute_safety`, sigs | 27 |
| lemma manifest and unfold-measure checks | 18 |
| `gate_elem_returns` | 8 |
| everything else (ADT/measure registration, warnings) | ~20 |

**Why it is not a contained fix.** The two big items are whole-program analyses over the merged
module, and the merged module is the user's code plus the whole stdlib. `skip_stdlib_bodies`
hides stdlib bodies from the VC walk, but `install` still decides reflectability for every stdlib
function, and `analyze` still builds the call graph over all of them. Both write global tables
(`Reflect_state`, `Refine_term.last_*`, `encoder_blocked`) that later stages read by span. The
stdlib's verdicts depend only on the stdlib (plus the type map and seed certificates), so two
fixes are plausible:

- **cache the stdlib part** across compiles, keyed like the stdlib tc-env;
- **restrict both passes to what user code reaches**: decls reachable from user decls, including
  names that appear only in refinement predicates and specs.

Either one touches the reflection and termination state machinery, which is a design change, not a
local fix. Separately, keying the VC cache by `HOME` as well as the project would remove the
~0.4 s first-compile penalty in a new directory.
