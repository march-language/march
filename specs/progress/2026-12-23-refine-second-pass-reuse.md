# Refinement stage on a large application: profile, and the fixed work removed (2026-12-23)

Package A2 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. The `refine` stamp was
the largest front-end stage of a forgepm compile (19% of a body-edit compile under
`forge build`). This entry is the profile the plan asked for and the change that came out of
it. The stage is now about 40% shorter on forgepm, with the same diagnostics.

## Profile (before the change)

forgepm `8b3ca15`, March `b3464979`, z3 4.16.0, 4-core Linux, about 21 000 decls. The compile
is the command `forge build` runs (`--compile --hot-reload Forgepm ...`), after a body edit
in `name_policy.march`, with a warm VC cache. `march check` is the command `forge build` runs
beside it. Temporary timers in `Refine_check.check_module_pass` and `Refine.discharge_raw`
(removed after measuring), and stack samples taken with gdb (no `perf` on the machine).

**The pass runs twice.** bastion has ten reflected functions whose metric certificate is
decided late (reflection R2), so `Refine_check.check_module` runs `check_module_pass` a second
time with the certificates seeded. Every number below is the sum of both passes.

| phase (both passes) | compile, s | `march check`, s |
|---|---|---|
| registration, `Refine_term.analyze` (forced by `diverges_conflicts`) | 2.12 | 1.25 |
| `Refine_reflect.install` | 1.06 | 0.79 |
| lemma gates | 0.21 | 0.13 |
| `collect_all_defs`, induction-hypothesis walk | 1.47 | 1.22 |
| lemma L4 and element-return gate (holds one build of the witness environment per pass) | 2.02 | 1.46 |
| final walk | 1.67 | 1.76 |
| **total** | **8.6** | **6.6** |

The final walk by owner of the body (both passes):

| bodies | leaf decls | compile, s | `march check`, s |
|---|---|---|---|
| stdlib | 12 882 | 0.45 | 0.36 |
| dependencies (bastion, depot, conduit, silo, beacon, ...) | 5 006 | 1.00 | 1.00 |
| the project | 3 180 | 0.15 | 0.15 |
| derived (`<none>` spans) | 170 | 0.005 | 0.003 |

**Solver against the OCaml side.** On the warm edit z3 answers nothing: 2 931 discharges, 290
decided without a query, 2 641 VC-cache hits (2 011 stage 1, 630 stage 2), 0 misses, 0 solver
calls. The VC cache already answers everything, so the whole stage is OCaml work. The
discharge path itself took 0.95 s: 0.79 s in `Refine_reflect.declared_logic_symbols` (a
substring search over the preamble that allocated a string per position), 0.14 s hashing
keys, 0.03 s reading the cache. A cold VC cache adds the solver: 14.0 s for the stage on the
same edit.

**Where the OCaml time went** (135 samples inside the stage): `Refine_term.analyze` 29%,
`Eval.eval_module_env` for the witness harness 14 to 20%, `declared_logic_symbols` 10%,
`List.mem` in `file_is_stdlib` / `is_stdlib_source_file` 9%; the rest is spread over the
walks.

**The stdlib-body skip.** Under `--hot-reload` it is off, as designed (the slot hashes read
`Reflect_state.check_frontier`). Under `march check` it is requested and skips nothing on
forgepm: bastion's `@[decreases]` sites come after the stdlib, and nothing before the last
metric site is skipped. So both commands walk the same bodies, and letting the skip apply
under hot reload would save at most the stdlib row above, 0.2 s per pass. Not done; filed as
`specs/todos/2026-12-23-refine-stdlib-skip-never-engages-with-dependency-metrics.md`.

## The change

All four remove repeated or wasteful fixed work. None skips a body, a query or a diagnostic.

1. **The second pass reuses what the first computed from the module alone**
   (`Refine_check.pass_memo`): the prepared module (markers expanded, migration inputs
   strengthened, anonymous records lifted) and the termination graph
   (`Refine_term.analyze`). Scoped to one `check_module` call and keyed on the module by
   identity. `MARCH_REFINE_PASS_MEMO=0` turns it off (an A/B switch for the tests).
2. **The witness harness keeps its interpreter environment for the second pass**
   (`Witness.restart`). The first pass built it by evaluating the whole program; the second
   pass prepared its own copy of the module, which `Witness.set_module` took for a new module,
   and evaluated the program again. The environment is now used again at the charge the
   first build made to the witness budget, and only when the build would be given the same
   fuel; otherwise it is built for real. So the function that first needs a witness has the
   same budget left as before.
3. **`declared_logic_symbols`** searches without allocating, and remembers the answer per
   symbol for the last preamble.
4. **`Typecheck_builtins.file_is_stdlib` and `Refine_encode.is_stdlib_source_file`** look the
   file up in a set built from the list, not with `List.mem` over about 150 files.

## Results

forgepm, body edit, warm caches, base and new interleaved, 4 runs a side, medians (range):

| | before | after |
|---|---|---|
| `refine` stamp of the compile | 7.9 s (7.7 to 8.8) | 4.7 s (4.6 to 5.1) |
| the compile, wall (run alone) | 35.6 s (34.5 to 42.0) | 31.7 s (31.0 to 31.7; first run 50.1 s) |
| `march check`, wall | 15.9 s (14.9 to 16.6) | 12.4 s (11.8 to 13.2) |

The first compile with the new binary (50.1 s) is not in the range: a new compiler digest
rebuilds what is cached per compiler.

## Guards

- `scripts/oracle-base.sh refine`: IDENTICAL (11 828 lines over 720 fixtures) against
  `b3464979`. It was RED first on a deliberate perturbation (`is_stdlib_source_file`
  answering false): `refine: CHANGED`.
- forgepm, base against new: the compile's diagnostics are byte-identical with a warm and
  with a cold VC cache, `march check`'s output is identical, and the hot-reload manifest is
  identical on every function row, `logic=` fields included (only the `cas_hash` line
  differs: it covers the compiler's digest).
- `test/test_refinecheck.ml`, group `refine-pass-memo`: the second pass builds no termination
  graph and no witness environment (and builds both with the switch off); its diagnostics
  equal the ones without the reuse; a dependency changed to break its contract is rejected
  on a warm build, under `--check` and under `--check --hot-reload`.

## Left open

- The second pass still repeats everything else, about 2.3 s per pass on forgepm:
  `specs/todos/2026-12-23-refine-late-certificate-reruns-whole-check.md`.
- `Eval.eval_module_env` cost about 0.5 s on forgepm for one witness environment. Its
  quadratic export scan was fixed in the same PR, because it had also pushed CI's stdlib
  doctest step over its limit: `specs/progress/2026-12-23-eval-module-export-scan-quadratic.md`.
- `Refine_term.build_graph` is still about 1 s (name resolution through `List.find_map`
  chains in `lookup`).
- Dependency proof reuse (plan A3p) would save little on a warm build: the dependencies'
  share of the final walk is 0.5 s per pass and is already all VC-cache hits.
