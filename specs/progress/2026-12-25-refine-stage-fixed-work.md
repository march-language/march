# Refinement stage on a large application, second round: profile and fixed work removed (2026-12-25)

Follow-up to package A2 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`
(`specs/progress/2026-12-23-refine-second-pass-reuse.md`). After A2 the `refine` stamp was again
the largest stage of a forgepm compile. This entry is the profile, the changes that came out of
it, and what was measured but left alone.

## Profile (before the change)

forgepm `3775d56`, z3 4.16.0, 4-core Linux VM, about 21 000 top-level decls in the program
with its dependencies and the stdlib. The compile is the command `forge build` runs
(`--compile --hot-reload Forgepm ...`; `--check` was added to stop it after the front end
while profiling), after a body edit in `name_policy.march`, with a warm VC cache. `march check`
is the command `forge build` runs beside it. The tables are from `main` `ee793679` (this
branch's merge base); the stack samples from `f32cc846`, two merges earlier.

Tools: wall-clock timers per phase (`MARCH_REFINE_PROF=1`, added here and kept:
`lib/refine/prof.ml`), and stack samples for the callers. `perf record --call-graph dwarf`
cannot attribute a sample taken in the C runtime (`caml_compare`, `caml_hash`) to its OCaml
caller, because OCaml 5 runs C on another stack; half of the samples ended there. So the
caller profile is `gdb`, attached once and interrupted every 20 ms (1 654 samples inside the
stage over four runs). `perf` gave the flat profile and showed no z3 process at all.

**Per pass and phase.** The pass runs twice (see the 2026-12-23 entry). Wall seconds:

| phase of `check_module_pass` | compile, pass 1 | compile, pass 2 | `march check`, pass 1 | `march check`, pass 2 |
|---|---|---|---|---|
| module preparation, resets, ADT and measure registration | 0.11 | 0.10 | 0.13 | 0.13 |
| `diverges_conflicts` (builds the termination graph) | 1.09 | 0.00 | 0.64 | 0.00 |
| `Refine_reflect.install` | 0.60 | 0.59 | 0.60 | 0.62 |
| lemma gates L1 to L3, L5 and the lemma manifest | 0.44 | 0.40 | 0.45 | 0.41 |
| `collect_all_defs`, parameter tables, signatures | 0.15 | 0.14 | 0.16 | 0.16 |
| `gate_unverified_posts_ih` | 0.85 | 0.83 | 0.86 | 0.80 |
| lemma L4 | 0.08 | 0.08 | 0.08 | 0.08 |
| `gate_elem_returns` | 0.54 | 0.56 | 0.49 | 0.39 |
| final walk | 0.93 | 0.96 | 1.06 | 0.99 |
| termination plan and finish, vocabulary warning | 0.13 | 0.13 | 0.14 | 0.12 |
| **total** | **4.92** | **3.79** | **4.61** | **3.70** |

The compile's two totals are its `refine` stamp, 8.7 s in that run (median of three: 8.9 s; the
task that asked for this measured 8.5 s for `f32cc846` on its machine). Refinement is 8.3 s of
a 21 to 23 s `march check`.

**By owner of the body** (every visit of a leaf declaration, in the gates and the final walk,
both passes; the compile):

| bodies | visits | seconds |
|---|---|---|
| stdlib | 16 762 | 0.69 |
| dependencies (bastion, depot, conduit, silo, beacon, ...) | 4 966 | 0.86 |
| the project | 3 076 | 0.20 |
| other declarations (types, impls, actors, tests) | 4 598 | 0.04 |

So 1.8 s of the 8.7 s is spent inside bodies, and the stdlib's part of it is 0.7 s. The rest
is work done once per pass over the whole program, whoever owns the code. Skipping unchanged
stdlib or dependency bodies (the plan's candidate) could save at most those rows; the fixed
work is where the time is.

**Solver against the OCaml side.** z3 answers nothing on the warm edit: 3 191 discharges, 292
decided without a query, 2 899 VC-cache hits (2 243 stage 1, 656 stage 2), 0 misses, 0 solver
calls. The discharge path is 0.30 s of the 8.7 s (0.22 s rendering and hashing the keys, 0.06 s
reading the cache). Everything else is OCaml work around the queries.

**Where the OCaml time went** (share of the samples inside the stage; a function's share
includes its callees):

| what | share | note |
|---|---|---|
| `Eval.eval_module_env` | 17.1% | five builds of an interpreter environment for the whole program: three for the witness (12.5%), two for `Lemma_reduce` |
| `Refine_reflect.install` | 12.8% | runs in both passes |
| `Refine_term.analyze` | 11.4% | `build_graph` 10.6%, of which name lookup 7.2% |
| `Refine_encode.resolve_sorts` | 9.1% | `infer_sorts` 6.2%; 3.6% in one scan, see change 3 |
| `Refine_resolve.resolve_call_gen` | 7.0% | a string comparison per `use` per enclosing prefix |
| lemma manifest digests | about 5% | `Refine_term.reachable_sccs` walked again for every callee of every lemma |
| `Refine_param.compute_safety` | 3.1% | a sweep over every definition until nothing changes |
| `Vc_cache.key_of_vc` | 3.0% | half of it `Solver.identity` checking that z3 was not replaced |
| `Witness.qualified_fn_name` | about 1.5% | walked the whole program per candidate |

The second pass as a whole is 43% of the stage.

## The change

Nothing here skips a body, a query or a diagnostic. Each item removes repeated work or replaces
a scan by an index that gives the same answer.

1. **The second pass reduces no lemma again** (`Lemma_reduce.restart`). A verdict of
   `@[by_reduction]` is a function of the module and the lemma; the first pass computed it in
   an environment built the same way. The second pass used to evaluate the whole program again
   for `Lemma_reduce`, and that build made the witness evaluate it once more
   (`Witness.env_state` set to `` `Unset ``, because a build rewrites the interpreter's
   dispatch tables). Both builds are gone. The witness is still charged for the build it no
   longer makes (`Witness.invalidate`, the same rule as `Witness.restart`: the first cost,
   under the same fuel, else a real build), so the candidates after it have the budget they
   had before.
2. **`Refine_term.build_graph` remembers its two name lookups per scope** (`lookup_global`,
   `is_extern`). Every table a lookup reads is complete before the walk, so an answer depends
   on the name, the scope and the file; the ambiguity a lookup found is stored with the answer
   and raised again on a hit. The enclosing prefixes of a path are computed once per path.
3. **`Refine_encode.adt_of_ctor`** asked which datatype owns a constructor by scanning every
   datatype's constructor list, for every constructor of every term whose sorts are inferred.
   It is an index now, rebuilt when `adt_ctors` changes (the table is written only through
   `adt_ctors_replace` / `_remove` / `_reset` / `_clear`), checked against the table on a hit,
   and falling back to the scan otherwise.
4. **The lemma manifest's digests** take the files of an SCC and of all it reaches from a set
   per SCC, built once from the successors' sets, instead of `reachable_sccs` per callee per
   lemma; predicate sites are found by file and line.
5. **`Refine_resolve.resolve_call_gen`** finds the `use`s of a scope in an index of the list
   it was last asked about (by identity), and `modpath_prefixes` is remembered per path.
6. **`Witness.qualified_fn_name`** finds a definition through an index by name span (identity
   still decides), built once per module.
7. **`Refine_param.compute_safety`** withdraws along reversed dependencies with a queue. The
   greatest fixpoint is the same in any order.
8. Smaller: `Reflect_state.float_sig` is a table (it built eleven strings per question);
   `Refine_reflect.record_of_fields_inst` compares lengths before it sorts.

`MARCH_REFINE_PASS_MEMO=0` still makes every pass compute its own (item 1 is under it).

## Results

forgepm, body edit, warm caches, `main` `ee793679` against this branch, each compiler built
in its own worktree and run alone, base and new alternating.

| | before | after |
|---|---|---|
| `refine` stamp of the compile (3 rounds) | 8.9 s (8.5 to 9.4) | 5.9 s (5.85 to 6.1) |
| the compile, wall (3 rounds) | 34.3 s (33.4 to 34.5) | 30.5 s (30.4 to 30.9) |
| `march check`, wall (8 rounds) | 23.2 s (20.8 to 25.1) | 19.7 s (17.1 to 21.9) |

`march check` drifted with the machine over its rounds (the first three: 21.0, 20.8, 21.3
against 17.1, 21.9, 18.8), so it got five more. The difference within a round is the steadier
number: median 4.0 s less, seven rounds of eight faster. Its CPU time went from 20.9 s to
17.5 s (medians).

Per pass after the change (same timers, one run): the compile 4.03 s and 2.26 s, `march check`
3.85 s and 2.38 s. By phase, compile: termination graph 1.09 to 0.63 s; lemma gates and manifest
0.84 to 0.30 s (both passes); `gate_unverified_posts_ih` 1.68 to 1.09 s; `gate_elem_returns`
1.10 to 0.61 s; `Refine_reflect.install` 1.19 to 1.05 s; the final walk 1.89 to 1.68 s. The
discharge counts are the same on both sides (3 191, all answered by the cache or without a
query).

## Guards

- `scripts/oracle-base.sh refine types ir` against `ee793679`: refine IDENTICAL (13 089 lines
  over 725 fixtures), types IDENTICAL (core AST over 1 208 fixtures, 12 902 diagnostic lines),
  ir IDENTICAL (656 programs).
- The refine oracle was shown RED on a deliberate perturbation first-hand: with
  `Refine_encode.adt_of_ctor` answering `None` (the new index broken, no fallback) it reported
  `refine: CHANGED`, 2 247 changed lines.
- forgepm, base against new: the compile's front-end output (399 lines of diagnostics) and
  `march check`'s output are byte-identical with a warm VC cache.
- `test/test_refinecheck.ml`, group `refine-pass-memo`, new case "the second pass reduces no
  lemma again, and the witness is charged the same": one `Lemma_reduce` environment instead of
  one per pass, fewer witness environments, **the witness budget left after the check equal to
  the run with `MARCH_REFINE_PASS_MEMO=0`**, and the same diagnostics.

A trap met on the way, now in the `march-debug` skill: a targeted `dune build bin/main.exe`
does not restage `_build/default/stdlib`, which the compiler prefers to the source tree. After
merging `main` (a new stdlib module) the branch's compiler was checking the previous stdlib
and looked faster than it was. The measurements above pin `MARCH_STDLIB` to each tree's
sources; the oracles already do.

## Left open

- **The second pass itself**, now about 2.1 s of the 5.9 s stage, behind a first pass of about 3.7 s:
  `specs/todos/2026-12-23-refine-late-certificate-reruns-whole-check.md` (numbers updated),
  and the design question of keeping metric certificates between builds:
  `specs/todos/2026-12-25-refine-metric-certificates-across-builds.md`.
- **Three interpreter environments in the first pass**:
  `specs/todos/2026-12-25-refine-first-pass-builds-three-interpreter-environments.md`.
- `Refine_reflect.install` is still run in full by both passes. Its time is spread over the
  per-function analysis and the template translation; no single scan stands out.
- `Solver.identity` re-checks on every key that no z3 appeared earlier on `PATH` and that the
  binary is the same file (about 1.5% of the stage before the change; one `access` per `PATH`
  entry ahead of z3, and this VM's `PATH` is long). It is deliberate (a z3 replaced mid-run must not store under the old identity), so
  it was left alone.
- The stdlib-body skip still skips nothing on forgepm
  (`specs/todos/2026-12-23-refine-stdlib-skip-never-engages-with-dependency-metrics.md`).
