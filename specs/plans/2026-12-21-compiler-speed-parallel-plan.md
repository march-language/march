# Compiler speed: parallel delivery plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development
> (recommended) or superpowers:executing-plans to implement this plan package by package. A
> package is one or more PRs; write each PR's named test first, see it fail, then implement.

**Date:** 2026-12-21. Fourth draft, after three source reviews (§11).

**Goal:** Cut the edit-to-binary time of a forgepm-sized app as early as possible, by running
independent lanes of compiler work at the same time, on the way to the sub-second target.

**Architecture:** `forge build` after an edit runs `march check` and `march --compile` side by
side, so its wall time is the longer of the two. Each has a lane here (front end, back end), with
three more (whole-program TIR, the resident compiler, audits) that touch other files. Coarse
caches that are sound by construction come first; the phases that change what the typechecker
guarantees come last, after audits.

**Tech stack:** OCaml 5.5.1, dune, LLVM/clang, z3, the March CAS (`lib/cas`), forge.

**Spec:** this plan schedules, and does not replace:
- `specs/plans/incremental-compiler-plan.md` (the target, Phases 0–8, the open decisions);
- `specs/plans/precompiled-stdlib-plan.md` (S2/S3 emitter units and object cache, S4–S7);
- `specs/plans/incremental-codegen-cas-baseline-4.md` (the numbers, as of 2026-12-03).

This plan governs sequencing and rollout gates. The source plans govern design except where
A3p defers skipping dependency proofs and B0 keeps RC tracing single-unit.

## Global constraints

- Release builds (`--opt 2`, including `--release` after Q1) keep whole-program checking,
  existing counter numbering and single-unit emission. Ignore split, parallel, object-reuse
  and dependency-layer switches for release, including explicit verification requests.
  Count these as fallbacks, never as successful candidate comparisons.
- B2a, B2b, B3 and B7 each run a release regression gate against the pre-PR compiler at
  fixed source paths, target, flags and toolchain. Require byte-identical emitted LLVM IR,
  matching diagnostics, stdout, stderr and exit status, and identical binary bytes where
  repeated reference links are reproducible. Exercise cold and warm caches with switches
  unset and forced (`MARCH_UNITS=2`, `module`, parallel clang and layers). Bypass outer
  binary hits in a separate pass to prove the backend emits one unit and reads no split
  objects. Include a warm dev build followed by release in the same cache.
- Every cache is either keyed on the exact bytes it was built from, or runs under a verify mode in
  CI before it becomes the default. A wrong key may cost time, never correctness.
- Every cache key includes the compiler identity, the target, and the build mode. Sanitizer,
  `--rc-trace`, `--debug-info`, hot-reload and `--compile-so` builds either get their own key or
  take the uncached path.
- New on-disk stores live under `~/.march/cas/` with a version suffix, are written by atomic
  rename, and are covered by `forge clean --cas` and a size trim from their first PR.
- A PR is either code motion (a differential guard shows no change) or a semantic change, never
  both. Prove each guard red on a deliberate perturbation before trusting it green.
- Each PR updates `specs/todos/` / `specs/progress/` and, when users can see the change,
  `CHANGELOG.md`.
- Each package reports before/after numbers from `scripts/compile-time-bench.sh`, taken interleaved
  in one session. Absolute seconds on this machine vary by 2.5× between sessions; compare within
  a table only.

## Review focus

Failure modes the source plans imply but no step there tests. Each is pinned by the package named.

1. **A sanitizer or RC-trace build is served a normal object** (this happened to the whole-binary
   CAS). B5 tests mode-specific keys and the RC-trace fallback.
2. **Two builds write the same cache entry at once** (forge runs check and compile together;
   several sessions share `~/.march`). B5 tests it for objects, A3 for typecheck layers.
3. **A cold `HOME` and a warm one produce different output** (three such bugs are in
   `specs/progress/`). A3 and B5 extend `scripts/determinism-oracle.sh` to layered and split builds.
4. **The object store fills the disk** (the artifact store reached 134 GB). B5 ships the trim.
5. **A project that replaces a stdlib module is served a cached stdlib layer.** A1 and A3 test
   that a replacement falls back to the from-scratch path with the same diagnostics.

### Verification gates for A3 and B7

- Before the first opt-in run, route the new switches through Forge and the driver. Force the
  relevant Forge check and build invocations even on a warm project. Bypass source and depend-mode
  binary hits for both verifiers, and post-TIR binary hits for split emission. Isolate writes so an
  experimental build cannot seed the reference run or a subsequent normal build.
- Run the reference with fresh state, whole-program typechecking and single-unit emission as
  applicable. Keep the cache under test enabled on the candidate side. Run cold, warm and after
  edits, including a run with the outer caches pre-populated. Count reference runs, candidate
  runs, completed comparisons and candidate cache hits separately. CI fails on a missing expected
  comparison, a warm pass with no expected hits or any mismatch. Record fallback cases separately.
- Prove each verifier fails by injecting a readable but incorrect layer result or a linkable object
  with changed observable behavior into a private warm cache. Require seven consecutive green
  days with these coverage checks before each default switch. Restart that soak after a mismatch
  is fixed.

---

## 1. Where the time goes: last measured 2026-12-03, stale since

forgepm, one-line edit, `forge build`, `--opt 0` (baseline-4 §17; compiler `69902fb8` plus
`ac317d9a`, forge at `55da69dff`):

| | time |
|---|---|
| whole build | ~12.9 s |
| `march check` | ~12.4 s |
| `march --compile`, running underneath | ~8.9 s |
| nothing changed | ~0.35 s |

**These are not today's numbers.** At least these landed afterwards, each with its own
`specs/progress/` file: the check lowers the program once instead of twice (12-03); the contract
gate reaches only what it needs (12-03; depot's check 9.2–11.0 s → 2.8–4.4 s); allocation facts
are lazy (12-03; 0.5–0.6 s per compile); the check lowers the stdlib lazily (12-05); refinement is
skipped when nothing needs checking (12-05); the atom-table scan; the stdlib env cache key.

So on 2026-12-03 the check was the longer of the two, and it may not be now. **Which of check and
compile is longer today is M1's first output**, and until it exists no lane is ranked above another.
Two things do not depend on it:

- `forge build` costs the longer of the two, so both have to drop to reach the target.
- `forge test` and a plain `march --compile` are compile-only, so back-end work pays there from
  its first PR.

Inside the compile, by share (baseline-4 §14, compiler of 2026-12-02):

| stage | share | lane |
|---|---|---|
| resolve, stdlib load | ~4% | D |
| typecheck (app and every dependency) | ~29% | A |
| refinement and proof passes | ~7% | A |
| TIR passes and the whole-program hash | ~27% | C |
| LLVM emission | ~9% | B |
| `clang -O0` | ~27% | B |
| link | ~1% | B |

## 2. Lanes

Five lanes can each hold one or two sessions at once. They are split by the files they own.

| lane | subject | owns |
|---|---|---|
| **M** | measurement | `scripts/compile-time-bench.sh`, baseline files |
| **A** | front end: check and typecheck | `lib/typecheck/`, `lib/refinecheck/`, the shadowing and typecheck regions of the driver |
| **B** | back end: emitter units and objects | `lib/tir/llvm_*.ml`, `lib/cas/`, `runtime/` registries, the emit, clang and link regions of the driver |
| **C** | whole-program TIR cost | `lib/tir/` passes other than `llvm_*` (their fresh-name counters included), the post-TIR key block of the driver until B5 starts |
| **D** | resident compiler | new `bin/serve.ml`, the driver's entry point, `forge/lib/cmd_build.ml` and `cmd_test.ml` |

Known collision points, each with a rule:
- **`bin/main.ml`** (9 206 lines). After Q1, D1 moves the non-`compile` commands out. After
  that, a lane edits only its own region of `compile`, in small PRs landed the day they are written.
- **`test/snapshots/`** stops at Perceus, so only a TIR-side change regenerates it. One such PR at
  a time.
- **`llvm_ctx.ml`'s counters** are edited by B1 and B2b. B2b starts after B1 merges.
- **The post-TIR key block** (`bin/main.ml`, about lines 6466–6650) reads front-end, TIR,
  capability and hot-reload values. C2 edits it in wave 1; B5 takes it over once C2 has merged.

## 3. Decisions needed before the lanes start

| # | decision | recommendation | blocks |
|---|---|---|---|
| 1 | Stdlib-module shadowing rule | Now: a forge task module (`mod Forge.Seed`) does not replace the stdlib's `Forge`, and a stdlib environment without the replaced modules is cached when no stdlib module depends on them. Next release: an undeclared replacement warns. | A1 |
| 2 | `feat/compile-dev-default-opt0` (one local commit, 2026-12-14, not pushed: plain `--compile` is `-O0`, `--release` is `-O2`) | Land it, before M1, since it edits the bench script. Its commit message reports 3.8 s → 2.1 s for a bare `march --compile`. | Q1 |
| 3 | First unit partition | Two units (stdlib-derived, everything else) to prove the store, then per source module. On forgepm two units save little (§5, B5); the value is per-module. | B5, B7 |

`lld` is already used on Linux when `ld.lld` is on `PATH`; macOS is a measurement (B6), not a
decision. The source plans' later decisions (dev-build inlining, dependency-ordered typechecking,
annotations at package boundaries, one resident process or two) wait for the audits in lane E.

## 4. Wave 1: days 1–10

### Initial prerequisites (§8 lists what can overlap)

**Q1. Land `feat/compile-dev-default-opt0`** (decision 2): rebase, full suite, PR. It edits
`scripts/compile-time-bench.sh`, `forge/lib/cmd_build.ml` and `bin/main.ml`, so it goes before M1
and D1. M1 harness preparation can start immediately in a scratch branch. Reconcile Q1's script
changes before merging the harness or collecting baseline numbers.

**M0. A forgepm that current `main` compiles. Hard blocker for M1's forgepm corpus, A3a, C1, E1,
E2 and every expected figure.** As of `specs/progress/2026-12-04-gc-space-overhead.md`, `main`
rejected forgepm with errors. **Done 2026-12-21:** forgepm `main` (`e91544d`) was already pinned to
March `main` `1d98fbb1` (forgepm#103, 2026-12-20), not to v0.9.0. It builds, checks and passes its
986 tests with March `origin/main` `3d2ea5ac`, dependencies at their locked versions, with no
forgepm change. conduit fails standalone on its own depot 0.4.1 pin (draft fix: conduit#22); it
compiles inside forgepm, which resolves depot 0.9.0.
- Do: build forgepm and its dependencies with a compiler from `main`. If it fails, migrate the
  packages (`forge fix` applies the ocap 8c-2 machine fixes) or file what blocks it.
- Fallback corpus until it does: depot's `march check`, `examples/topology_app`, and
  `test/stdlib/test_dataframe.march` under `--compile --test`.
- Done: forgepm and dependency commits that compile, recorded in the baseline file.

**M1. Re-baseline, with forgepm and edit kinds in the harness.**
- Files: `scripts/compile-time-bench.sh`.
- Add: `--corpus forgepm --forgepm-dir DIR`; scenarios `edit_body`, `edit_sig`, `edit_type` and
  `noop`; for each, the wall time of `forge build` and `forge test`, and the check's and the
  compile's own times and `--timings` stamps. Add the `test_dataframe` corpus with `rename_test`
  and `add_test` edits.
- Done: `specs/plans/incremental-codegen-cas-baseline-5.md` exists and states which of check and
  compile is longer today; the script exits non-zero when a scenario fails to build.

**D1. Move the other commands out of `bin/main.ml`.** Code motion. Lands before A1 starts, since
both edit `run_check_cmd`.
- PR 1: the helpers `run_check_cmd` shares with `compile` (`resolve_imports`,
  `get_stdlib_tc_env`, `run_refine_passes` and about seven more) move to `bin/driver_common.ml`. A
  `bin/` module cannot refer to `Main`, so this has to come first.
- PR 2: `run_check_cmd` (352 lines) to `bin/cmd_check.ml`, `run_test_cmd` (317) to
  `bin/cmd_test.ml`, the `print_refine_*` group to `bin/refine_reports.ml`.
- Guard: the three oracles all enter through `compile`, so they do not cover these commands.
  Build a differential first: `march check` and `march test` output and exit codes over
  `test/errors`, the `test_reports` and `stdlib_march` suites and the forge suite, old binary
  against new. Prove it red.
- PR 3: the file-size check of §9.4.

### Then, in parallel

**A1. Shadowing no longer turns off the stdlib typecheck cache.** Decision 1. After D1.
- Step 1 is a failing fixture. The strip sites compare whole module names (`bin/main.ml:4636`,
  `:8145`) and `mod Forge.Seed` parses to one module named `Forge.Seed`, so it is not yet clear
  from the source how a task module strips `Forge`. Reproduce it before changing anything.
- Change 2 needs the stdlib's module dependency graph, which the driver does not have (baseline-4
  §10 used a text script). Name its source in the PR; a wrong answer is the poisoned cache
  described at `bin/main.ml:4640-4652`. `no_shadowing` also gates the JIT (`:5210`).
- Test: a project with a forge task module gets a stdlib cache hit on its second check; a project
  replacing `Crypto` (which has stdlib dependents) takes the from-scratch path; diagnostics
  unchanged (`scripts/types-oracle.sh`).
- Expected: forgepm's **check** only (its compile already uses the cache since the package
  renames). Not measured on the check; baseline-4 §13's 2–4.5 s was the compile, in a slow
  session. Scaled, roughly 1–2 s. M1 says whether the check is still worth it.

**A2. The fixed refinement cost: re-measure, then decide.** Two todos cover it:
`2026-12-02-refinement-fixed-cost-per-compile.md` (profile: 0.40 s warm; `Refine_reflect.install`
146 ms, `Refine_term.analyze` 95 ms) and `2026-12-04-refine-check-fixed-cost-per-compile.md`.
Since then the 12-05 skip took programs with nothing to check to about 0.03 s.
- Do: re-profile on forgepm, where the skip does not apply. Caching the stdlib's share of the two
  segments saves at most 241 ms; the first todo calls the full fix a design change.
- Done: a number for forgepm and a go/no-go. If go, the cache lives under `~/.march/cas/`, not
  beside the VC cache under the cwd.

**A3a. What the check spends outside typecheck.** Measurement only, needs M0. Split forgepm's check
with `--timings` into typecheck, lowering, the contract and capability passes, and the rest.

**A6. Move the grant checks out of `typecheck.ml`.** Code motion, any time (§9.3).

**B0. Runtime registries take more than one registration.**
- Files: `runtime/march_runtime.c` (`march_fn_table_register`, `march_rc_sites_register`).
- Scope: support multiple function tables. Track each table's own text bounds and sorted index.
  Complete registration before the first lookup or replace the current single `pthread_once`
  initialization with a scheme that handles later registrations.
- Keep `--rc-trace` on the single-unit path through B7, even with an explicit split request.
  `llvm_rc_trace.ml` restarts integer site IDs at zero. Appending name tables would make events
  ambiguous. Leave `march_rc_sites_register` unchanged until there is a global site-ID design
  and a test that attributes events from two units with the same local ID.
- Test: resolve PCs in both tables, reject PCs in gaps and at exclusive end bounds, exercise
  repeated lookup and run the native suite. B3 tests the trace fallback with a real trace.

**B1. Split `emit_module` with one unit, byte-identical.**
- Files: `lib/tir/llvm_toplevel.ml` (`emit_module`, line 1771, about 900 lines), `llvm_ctx.ml`.
- Produces: `prepass` (whole-program facts, read-only after it returns), `emit_unit` (one unit's
  functions to a `unit_ir` record carrying its text and what the finaliser reads today from global
  accumulators and text scans), `emit_shared` (runtime tables, `main`, registrations).
- Guard: `scripts/ir-oracle.sh` zero diff.

**B2a. TIR-side counters per function.** Parallel with B1; these files are lane C's, so no C
package regenerates snapshots while this is open.
- Prior work: `specs/progress/2026-11-26-function-local-fresh-counters.md` did lowering, TRMC and
  auth names, pinned by `test/test_fresh_names.ml`, and lists what remains: Perceus `$rc_`, Fusion
  `$nafuse_`, `Join_points`, the inliner, drop. Start from that list (the review found sites at
  `inline.ml:152`, `join_points.ml:140-143`, `drop.ml:215`).
- Test: extend `test_fresh_names.ml`, regenerate `test/snapshots/` only if `$rc_` changes and
  run the release gate in Global constraints.

**C1. TIR audit on forgepm.** Measurement only, needs M0. Time each pass window; mark each
per-function, per-call-group or whole-program, and what it reads beyond the function.

**C2. Hot-reload hash tables only when used.** `Pipeline.hash_module`'s result is the post-TIR
artifact key and is always read, so it cannot be skipped. What can go: after it, `add_hdef`
(`bin/main.ml`, about 6538–6551) hashes every function again to fill the hot-reload and remote
tables on every build.
- Measure: `cas-hash` ends before `add_hdef`. Add separate stamps around the second hash walk
  and pre-opt fallbacks, then measure on forgepm before deciding what to optimize.
- Do: if reuse pays, let `Pipeline.hash_module` optionally retain the original `Hash.hash_fn_def`
  results before folding in callees. Keep Merkle hashes for artifact keys and non-transitive
  hashes for slot identity. Preserve pre-opt fallbacks for eliminated functions, RPC stubs and
  remote constants. Skip table construction only when all consumers are inactive.
- Guard: a leaf-only body edit in a non-inlined caller chain changes only the leaf reload slot
  while the caller's Merkle hash changes. Check `march query key` and `why-miss` against the old
  compiler, run `test_cas`, `test_cas_b7` and the RPC-constant test.

**D2. Make request initialization explicit.** Pass `main ~argv ~cwd` and use `Arg.parse_argv`.
- Audit eager environment reads in the driver and linked libraries, including values forced
  during parent warm-up. A fork inherits already initialized OCaml values. For each input,
  document whether the child resets it, the parent keys and initializes it from the request,
  or the request must use one-shot mode. Keep ordinary child-local exits and late reads.
- In the child, install the complete request environment and cwd, reset request-dependent
  state to defaults, apply environment overrides, then parse CLI overrides before doing work.
  In particular, replace the startup-only read in `lib/refine/solver.ml:82–85` with reusable
  initialization for both solver limits. Forge supplies `MARCH_REFINE_RLIMIT` from the project.
- Acceptance before D3: fork from a scrubbed test parent and compare effective main and stage-2
  limits, proof verdicts, diagnostics and exit codes with one-shot invocations. Alternate projects
  with low, high and unset limits. Include a conflicting `--refine-rlimit` and repeat the first
  request. Use a limit-sensitive fixture and bypass cached verdicts.

**M2. Unit-stability check as a test.** The prototype's `unit_stability.py` becomes
`test/test_unit_stability.ml`, registered in `scripts/run-tests.sh`, `scripts/affected.sh` and
`scripts/test-affected.sh`. It pins, for `examples/topology_app` and three edit recipes, how many
units' IR text changes. Capture the pre-change counts before accepting B2b or B4. Each PR
lowers the relevant pins and explains any remaining churn.

**E1, E2.** The typecheck and order-dependence audits (§5, lane E). Need M0.

## 5. Wave 2: weeks 2–5 for implementation, then finish the soaks

### Lane B

**B2b. Emitter counters per function and per unit.** After B1. Acceptance requires M2.
- SSA names and labels restart per function (`fresh`, `llvm_ctx.ml:484`); the string-constant
  counter (the review found `str_ctr` at `llvm_ctx.ml:1037/1066/1435`, `llvm_ctor_desc.ml:440`,
  `llvm_data.ml:333`) numbers per unit.
- Guard: dev IR text changes. Run the full suite, `llvm_ir_validity_gate`, the determinism
  oracle, M2 and the release gate in Global constraints.
- The make-or-break item: on forgepm a body edit changes 158 of 167 units today and 4 with
  per-unit numbering (baseline-4 §15).

**B3. More than one unit.** Needs B0, B1. Switch `MARCH_UNITS=1|2|module`, default `1`.
- Cross-unit `declare`s from the real kind table.
- `$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*`, `__drop$<ty>` and shared specialisations
  `linkonce_odr` in each unit that demands them.
- Capability markers (`__march_cap_*`): duplicates were the one link failure the prototype hit
  (baseline-4 §4).
- The native atom namer's registry fallback; drop registrations one per unit.
- Runtime tables, test names, the test table and file-name strings in the shared unit.
- Test: with `MARCH_UNITS=2`, every `bench/*.march` and `test/native` fixture links and prints
  the same output and exit code; the capability-absence test; panic locations, atom names and
  leak deltas across units. Request split emission with `--rc-trace` and assert one traced
  unit and correct site attribution. Exercise split builds with outer binary caches bypassed.
  Run the release gate. Parameterize the cross-unit suite for reuse in B7. Include FFI shims,
  actors, panic locations, function and drop registration, atom names, capability absence,
  leak checks and test discovery and execution. Put caller and callee in different modules
  and assert actual unit placement for each split case. Use deterministic fixtures or compare
  defined invariants for scheduling-sensitive output.

**B3p. Experimental parallel `clang -c` over units.** Needs B3. Keep function-count partitioning
behind an explicit experimental switch, separate from B4's production partition and object store.
Measure cold and edited builds against serial clang at the same partition and compare against
parallel compilation of B4's stable units once available. Record wall time, peak memory and
changed units. Decide separately whether to adopt parallel scheduling. B4 and B5 need not wait.

**B4. Partition by provenance.** Needs B3. Acceptance requires M2. Drop and actor lowering record
provenance for their glue. Assign each function to its source module by provenance and keep
stdlib-derived code together until B7. Lower M2's pins to the prototype's.

**B5. The object store.** Needs decision 3 and B2a, B2b, B3, B4 and C2 merged. Review-focus items 1–4.
- PR 1 (code motion): the emit, clang and link region of `compile` into `bin/stage_backend.ml`
  (§9.2). No oracle reaches that region, so build its guard first.
- Files: new `lib/cas/object_store.ml`.
- Produces: `Object_store.find_or_build` returns a path pinned in a private build directory
  until the linker exits. Hard-link the immutable cached object there or copy from an open
  descriptor across filesystems. Retry lookup/build if trim wins before pinning. Release pins
  on success, failure and cancellation. The store under `~/.march/cas/objects-v1/` uses
  `BLAKE3(unit IR text ++ compiler identity ++ cc identity ++ target ++ build mode ++ flags)`.
- Test: keys distinguish sanitizer, debug and target variants. RC tracing bypasses split reuse.
  Two concurrent builds of one unit leave one valid object. Pause after pinning, trim the cache
  from another process, then link and run successfully. Also force eviction before pinning and
  check retry and cleanup. Extend `scripts/determinism-oracle.sh` to cold and warm split builds.
  After a **new-string** and a **new-function** edit (a leaf-literal edit hits even without B2),
  `MARCH_ECHO_CC` shows clang running on one unit.
- Expected with two units: on topology (93% stdlib) about a third off a compile; on forgepm
  (30% stdlib) at most 30% of clang, about 8% of a compile. The forgepm value comes with B7.

**B6. `lld` on macOS.** Measure, then switch or record why not.

**B7. One unit per source module.** Needs B5 and B2 having met M2's numbers.
- Run `MARCH_UNITS_VERIFY=1` with `MARCH_UNITS=module` for app and dependency code. For every
  soak run, compare directly against a single-unit native build on both the `test_oracle`
  corpus and B3's complete cross-unit integration suite, cold, warm and after edits. Compare
  build and run status, output, diagnostics and B3's invariants. Interpreter divergence
  exemptions cannot waive native differences. Count expected comparisons per suite and fail
  if a required split case silently falls back or runs in one unit.
- Include the release gate. Enable by default for eligible `--opt 0` builds only after both
  suites meet the verification gates above for the full soak in §8.
- Expected: forgepm's clang ~6 s → ~0.3 s (incremental plan, Phase 1).

### Lane A

**A3. Dependencies typechecked once** (incremental plan, Phase 2; read its bullets first).
- Files: new `lib/typecheck/typecheck_layer.ml`; new `bin/stage_typecheck.ml`.
- Do: the stdlib and each dependency package become closed layers cached under `~/.march/cas/`,
  keyed on the package's sources, the compiler identity, the layers beneath, and the typechecker
  globals that differ between check and compile (`bin/main.ml:4712-4722` against `8158-8164`). The
  app is checked on top by `check_module_core` with the same grant and bound checks as a
  whole-program check. Keep all existing dependency proof passes enabled on cold and warm
  builds. Preserve the existing stdlib skip conditions. A typecheck hit proves no obligations.
- Key each source by bytes, exact span filename, absolute lexical path, real path and resolved
  package owner. Include the ordered resolution roots, package roots, selected module set and
  active grant and edge digest. Resolve these inputs anew per request. A changed checkout,
  symlink target or ownership mapping invalidates the layer. Fall back if identity is ambiguous.
- Clear prior grant decisions and recompute grant and bound checks against the current program
  and active project on every hit. Never import proven grant or edge decisions from the layer.
- Settle pruning in PR 3. A closed layer that checks unreachable modules can revive name
  clashes. Require equivalent visibility and diagnostics or use the whole-program path.
- PR 1: move shared code into `Stage_typecheck` for both `compile` and the check.
- PR 2 requires E1. Specify copy, share or reset for all 44 mutable `env` fields and restore,
  recompute or invalidate for every observable side table and counter. Test inventory coverage.
  Include `Typecheck._counter`, `_record_names`, the span-keyed type map, and `Json_dispatch`
  decoder and schema decisions. Restore or recompute required entries after resets and before
  lowering. Round-trip mutable state per use and reject layers with incomplete state.
- PR 3: replace the existing stdlib cache without changing behavior.
- PR 4 requires E2 review. Enable dependency layers behind `MARCH_TYPECHECK_LAYERS=1` only for
  cases with equivalent ordering semantics. Fall back for unresolved differences.
- PR 5: `MARCH_INCREMENTAL_VERIFY=1` compares whole-program and layered diagnostics, app types
  and lowered dependency TIR on compile fixtures under the verification gates above.
- PR 6: enable eligible dev builds after the full soak in §8.
- Test: `scripts/types-oracle.sh` in both modes, a concurrent check and compile writing one
  compatible layer, review-focus items 3 and 5, and a type-correct dependency with a failing
  refinement. Require the same diagnosis and exit status with a fresh and a reused layer.
- Exercise derived JSON decoding in a dependency. Compare lowered TIR and executable behavior
  against a clean whole-program run with cold and warm layers. Remove a required dispatch entry
  deliberately to prove the guard detects it.
- Share a cache between identical sources in two checkout roots, then access one through a
  symlink and retarget it. Edit grants in place to revoke and restore a required permission.
  Assert misses on identity changes, hits on unchanged repeats and one-shot whole-program
  agreement on span paths, ownership, diagnostics and acceptance or rejection.
- Expected: typecheck ~6.5 s → ~2–2.5 s in the compile (incremental plan), and a comparable
  saving in the check.

**A4. The check's remaining passes**, only if A3a's numbers justify it.

**A5. Undeclared stdlib replacement warns** (decision 1, second half), with `specs/lang/` updated
and `scripts/gen-lang-docs.py` rerun.

### Lane C

**C3. Whatever C1 ranks first.** Candidates to confirm, not assume: `Opt.run`'s fixpoint rounds at
`--opt 0` and the alloc-contract window (already cut by the 12-03 lazy allocation facts). Each is
its own PR with `bench/` run-time numbers beside the compile-time ones.

### Lane D

**D3. `march serve`** (incremental plan, Phase 3). Requires D2's initialization audit and tests.
  Repeat D2's alternating-project matrix through live servers before and after warm-up.
  Reuse a server for matching keys and check isolation across distinct environment digests.
  Resolve parent cache inputs from the request before loading any warm state.
- PRs: (1) the fork server with a scrubbed environment, the request carrying argv, cwd and
  environment; (2) forge's compiler calls as argv plus environment in one `Compiler_call` module,
  with auto-start and a one-shot fallback; (3) the parent keeping the parsed stdlib, the
  resolver's file cache and the layers warm; (4) a CI job running the suite through the server.
- Include request IDs and cancellation in PR 1. Track the worker and its subprocesses per
  request. On cancellation or client disconnect, terminate and reap the worker, ensure its
  subprocesses have stopped and release build pins before acknowledging cleanup to a live client.
  Keep the server and unrelated requests running.
- In PR 2, have Forge wait for cleanup before deleting staging on a failed check. If the
  connection breaks, isolate staging until cleanup is confirmed. Only fall back automatically
  before dispatch or after the previous request is known to have stopped.
- Test: binaries and diagnostics byte-identical to one-shot mode on the corpus and forgepm.
  Fail a check during a deliberately slow compile with a child process. Assert no surviving
  worker or child, no late writes, staging removed, previous binary intact and a concurrent
  request unaffected. Repeat with client disconnect and verify the next build succeeds.
- Expected: ~1–2 s off every build.

### Lane E: audits, one session each

**E1. Typecheck audit.** Time each whole-program sub-pass on forgepm. Trace every observable
side effect of checking through later consumers, including tables outside `lib/typecheck`.
Record producer, reset point, consumer and replay policy for each. Hand the inventory to A3 PR 2.

**E2. Order-dependence audit.** Behind a scratch switch, check modules in dependency order; run
the corpus, forgepm and its dependencies. Classify every changed result and review the list
before A3 PR 4. Give each difference a regression fixture and a fix or explicit fallback.

C1 is the third audit.

## 6. Gate after wave 2

Re-measure with M1. What the source documents support, on the 2026-12-02 compiler:

| package | saving on forgepm | applies to | basis |
|---|---|---|---|
| Q1 | 3.8 s → 2.1 s on a small program | bare `march --compile` only | the branch's commit message |
| A1 | roughly 1–2 s | the check | scaled from a compile measurement; not measured on the check |
| A2 | at most 0.24 s | check and compile | profile, 12-03 |
| C2 | unknown | compile | not measured |
| A3 | typecheck 6.5 s → 2–2.5 s; the proof passes' share (about 7% of a compile) is not reduced, since dependency proofs stay on until A3p | check and compile | incremental plan, estimate for typecheck only |
| B7 | clang ~6 s → ~0.3 s | compile | incremental plan, estimate; unit stability measured |
| D3 | ~1–2 s | every build | incremental plan, estimate |

Wave 1's proposed one-to-two-second saving depends on reproducing A1 and measuring the gap
between check and compile with M1. Credit only the observed wall-time reduction. A3's typecheck
figure does not depend on proofs, so it stands as an estimate until A3's PR 4 can be measured.
Re-estimate B7 with the measured partition and link costs.

Then decide, with E1, E2 and C1 in hand: whether Phases 4–6 go ahead as written; the language
decisions they need; and whether S4–S7 of the precompiled-stdlib plan are still wanted for cold
starts once the server holds the stdlib warm.

## 7. Wave 3: after the gate

Re-plan at PR granularity once the gate's numbers exist. A3p belongs to Phase 5 alongside
the proof-pass state work and requires A3. It does not block wave 2.

| lane | work | source |
|---|---|---|
| A | per-module typecheck: dependency-ordered checking, the interface hash, incremental capability rows | incremental plan, Phase 4 |
| A | A3p dependency proof reuse and per-function proofs, with `lib/refinecheck`'s module-level state in one record | Phase 5 |
| C | incremental TIR and emission, per call group; the pass table of §9.3 | Phase 6 |
| D | stages move from the forked child into the parent, one at a time; each move converts that stage's `exit` calls, environment reads and flag reads to values | Phases 4–6 |
| F | boundary groundwork: per-full-name collisions, the summary record, lowering state as a value | precompiled-stdlib plan, S4; each item stands alone and can start in wave 2 |
| F | staged pipeline and the stdlib artifact on disk | S5–S7, Phase 8 |
| B | `lib/` as one artifact for `forge test` when only test files changed | S8a |

**A3p. Dependency proof reuse.** Separate follow-up after A3, outside the wave-2 critical path.
- Before skipping a body, require a successful proof result keyed by the dependency body, all
  contracts and reflected logic it used, relevant whole-program facts, compiler and solver
  identities, solver limits and proof options. Recheck on a miss, incomplete evidence, timeout
  or solver failure. Preserve diagnostics and any downstream proof facts.
- Keep the full walk whenever a consumer needs unreplayed state. Cover the exceptions in
  `refine_skip_stdlib_bodies`, including reports, audits, reflection, hot reload, debugging and
  solver health. Compare diagnostics, reports and exit status against the full walk. Change a
  previously proved dependency to violate its contract and verify rejection on a warm build.
  Before enabling reuse, apply the same verification gates with a full proof walk as reference.

## 8. What runs at the same time

| Window | Work |
|---|---|
| Day 1 | Start M0, B0, B1, B2a and M1 harness preparation. Resolve decision 2 before landing Q1. |
| Remainder of week 1 | After Q1, start D1 and integrate M1. Capture M2 pins. Run the audits as M0 permits. |
| Weeks 2–4 | Finish wave 1, then run A3, B2b through B5, C3 and D3 as prerequisites land. B3p and B6 are independent experiments. |
| Week 5 | Finish B7 and start the soak with both the oracle corpus and B3's full module-mode suite. A3 can start its own soak once PR 5 lands. |
| Week 6 or later | Reserve seven full green days for B7 after its verifier lands. Finish both soaks, switch eligible defaults independently, re-measure and hold the §6 gate. |

Hard dependencies:
- Decision 2 before Q1. Q1 before M1 integration and D1. Decision 1 and D1 before A1.
  M0 before M1's forgepm runs, A2's forgepm profile, A3a, C1, E1, E2 and every expected figure.
- B2b after B1. M2 baseline before accepting B2b or B4. B3 needs B0 and B1. B3p and B4 need
  B3. B5 needs decision 3, B2a, B2b, B3, B4 and C2 merged. B7 needs B5 and M2 targets met.
  B3's complete integration suite must pass in module mode throughout B7's soak. B2a, B2b,
  B3 and B7 each require the release gate.
- E1 before A3 PR 2. Review E2 differences and fallbacks before A3 PR 4. A4 needs A3a.
  A3p follows A3 in wave 3 alongside Phase 5.
- D2 follows D1. D3 requires D2's eager initialization audit and passing fork tests.
  Parent layer reuse also requires A3's layer interface.
- Each soak starts only when its verifier demonstrates both paths and catches the seeded fault.
  Move the gate if either soak slips. No calendar deadline shortens a soak.

## 9. Modularizing the large files along the way

### 9.1 What happened after the August decomposition

It moved code into new modules, proven byte-identical. The files it shrank have since grown past
where they started:

| file | before (Aug) | after it | today | non-merge commits since 1 Sep |
|---|---|---|---|---|
| `lib/typecheck/typecheck.ml` | 14 957 | 6 448 | 16 059 | 226 |
| `bin/main.ml` | 5 402 | 4 198 | 9 206 | 292 |
| `lib/refinecheck/refine_check.ml` | 7 416 | 1 881 | 11 837 | 173 |
| `compile` (one function in `main.ml`) | 2 431 | 2 232 | ~3 950 | |

Two causes, and they need different remedies.

- **Nothing stopped the growth.** `typecheck.ml` gained about 9 500 lines of features (grants,
  diagnostics, actors). Its grant-check band (about lines 11 968–14 184) uses nothing from the
  inference recursion, only 11 diagnostic helpers; it was appended there because appending to the
  end of an `include` chain is the easy place. New `typecheck_*.ml` files were created in the same
  months, so the habit exists when the seam is obvious. Remedy: a size check (§9.4) and moving
  self-contained bands out (§9.3).
- **Some code can only go where the state is.** `compile` is one function whose local bindings,
  closures and refs (`stamp`, `replay_log`, `source_cas_state`, the lazy `shared_check`) flow from
  the parser to the linker. A new step has to go inside it. Remedy: stage boundaries that pass
  values, which the speed work needs anyway (§9.2).

`Contract_pipeline` (lifted from `main.ml` on 2026-09-03 as a function returning a `result` record,
shared by the driver and the LSP, 574 lines today) is the model for the second kind.

### 9.2 `compile`: lift two stages now, the rest as they move into the server

A full split of `compile` into stage calls is not a wave 1–2 goal. About half of it has no stage:
the source-level CAS and formatter (`4120–4359`), mode dispatch (`4890–5278`), the hot-reload
manifest and schemas (`5902–6346`), the JS and WASM arms, the `--emit-llvm` arm, the JIT and the
interpreter. Its boundaries carry closures and refs, and the back-end region alone uses 23 helpers
and 16 flag cells from `bin/main.ml`.

What waves 1–2 lift, each because a speed package cannot be written cleanly without it:

| stage | module | lifted by | in | guard |
|---|---|---|---|---|
| back end (emit, clang, link) | `bin/stage_backend.ml` | B | B5, PR 1 | new: see below |
| typecheck (shared by check and compile) | `bin/stage_typecheck.ml` | A | A3, PR 1 | `types-oracle`, `test/errors`, D1's check differential |

- Stage modules start in `bin/`. `lib/driver/` cannot depend on `bin/`, and its dune lacks
  `march_cas` and `unix`; a stage moves there when the helpers it uses have moved, which is when
  the server or the LSP needs to call it.
- **The back-end lift is August's task A5, which was not started because no oracle reaches that
  region** (`specs/progress/2026-08-27-main-ml-target-a-decomposition.md`). Its guard has to be
  built first: for every `bench/*.march` and `test/native` fixture, compile with the old and new
  compiler under a private `HOME`, cold and warm CAS, and compare program output, exit code and
  the `MARCH_ECHO_CC` command lines. Prove it red.
- Stays in `compile` for now, listed so nobody plans around it: everything named in the first
  paragraph, and the post-TIR key block.
- The remaining stages (load, proof, TIR) are lifted in wave 3, each when it moves from the
  server's child into its parent. That move is also when the stage's `exit` calls, `Sys.getenv`
  reads and flag-cell reads become values. D2 handles eager request inputs earlier because
  children inherit them. The rest can wait. `bin/main.ml` also has a catch-all handler
  (`7690–7709`) that relies on `exit` not raising.

### 9.3 Inside the libraries

| file | today | change | kind | package |
|---|---|---|---|---|
| `llvm_toplevel.ml` | 2 673; `emit_module` ~900 | `prepass`, `emit_unit`, `emit_shared` in their own files with `.mli`s; accumulators leave the emitter context for the `unit_ir` record | needed for units | B1 |
| `typecheck.ml` | 16 059 | the grant-check band (about 2 200 lines, `check_dep_grants` 998 among them) to `typecheck_grants.ml`, placed below `typecheck.ml` in the `include` chain | code motion, any time | A6 |
| `typecheck_env.ml` and E1 inventory | 44 mutable `env` fields plus external state | test field policies and replay rules for observable side effects. Keep the existing record layout | needed for layers | A3, PR 2 |
| `refine_check.ml` | 11 837; `visit_inner` 1 210, `check_module_pass` 1 147 | the segments the 12-03 profile timed with temporary stamps become named functions with permanent `--timings` stamps | only if A2 is a go | A2 |
| `forge/lib/cmd_build.ml`, `cmd_test.ml` | compiler calls built as shell strings | one `Compiler_call` module | needed for the server | D3, PR 2 |
| `contract_pipeline.ml` and the passes | pass order is code | a pass table: name, scope, what it reads beyond the function, `run`. C1 produces it as a document first | wave 3 | Phase 6 |
| `lib/refinecheck/` | about 177 module-level refs | one state record created per check | wave 3 | Phase 5 |

Left alone, as August concluded: `infer_expr`'s recursion group (2 530 lines), `check_decl` and the
module entry point (they cannot move above `Typecheck` without a dependency cycle), `emit_case`,
the builtin tables, `eval.ml`.

### 9.4 A size check, so it holds this time

**`scripts/check-file-budget.sh`** with `scripts/file-budget.txt`, added by D1's PR 3 as a CI check:
- one line per file over 2 000 lines in `bin/`, `lib/` and `lsp/lib/`, holding a ceiling of
  today's size rounded up to the next 500. Slack matters: these files take two or three commits a
  day, and an exact pin would make the budget file a merge conflict for every feature PR;
- a file not listed fails when it passes 2 000 lines;
- raising a ceiling is an edit a reviewer sees; a lift lowers it in the same PR.

A check on global-state counts (module-level tables, `Sys.getenv`, `exit`) is deferred to wave 3,
when stages move into the server's parent and those counts have to fall. It needs a real parse, not
a regex: a regex counts comments, and a per-directory total lets an addition and a removal cancel.

### 9.5 What it costs

Five code-motion PRs in waves 1–2 beyond what the speed packages already do: D1's three, A6, and
the back-end lift with its guard. The guard for the back-end lift is the expensive one, and it is
also what makes B5 and B7 safe to change.

## 10. Self-review notes

- **Coverage.** Incremental plan Phase 0: A1, A2, M1 (the rest landed, including several items
  after baseline-4). Phase 1: B0–B7. Phase 2: A3 and deferred A3p. Phase 3: D1–D3. Audits: E1, E2, C1. Phases 4–8
  and S4–S7: wave 3, by reference.
- **Not in the source plans:** B3p, D1, C2, Q1, A6, the back-end differential guard, the size check.
- **Unverified by the author:** how a forge task module
  strips `Forge` (A1, step 1); what `add_hdef` costs (C2); the line anchors the review supplied
  for counters and for regions of `compile`. Each package's first step checks its own.

## 11. Review record

First draft reviewed 2026-12-21 by an independent read of the source. What it changed:

1. The timing table was presented as today's; it predates at least seven landed fixes. §1 now
   says so and M1 re-measures before lanes are ranked.
2. M0 was a footnote; it is a hard blocker with a fallback corpus.
3. Wave-1 savings were overstated: A1's figure was a compile measurement applied to the check;
   A2's target was unreachable. §6 now lists each saving with its basis.
4. C2 proposed skipping a hash that is always read. It is now the hot-reload tables only.
5. B5's "a third off" was topology-only; forgepm's two-unit figure is about 8%. B5 also needs B2
   and B4.
6. The stage table did not match `compile`: half of it has no stage, the back-end lift has no
   oracle (August's A5), and `lib/driver` cannot hold it yet. §9.2 is cut to two lifts.
7. D2 converted exits and environment reads the fork server does not need, across every lane's
   files. It was cut to argv and cwd, with the rest moved to wave 3. (The third review widened
   it again to cover eager request initialization; see below.)
8. D1's guard did not cover the commands it moved, one size was wrong (`analyze_gc_trace` is 105
   lines and is no longer moved), and it collided with A1. D1 now lands first with its own
   differential.
9. B2 ignored the 2026-11-26 per-function counter work and overlapped B1. Split into B2a and B2b.
10. B3 omitted capability markers, the atom-namer fallback, per-unit drop registrations and test
    strings.
11. A3 dropped the `env` regrouping and gained the pruning question, the globals in the key, a
    concurrent-writer test and a rule that proof passes skip dependency bodies. (The second
    review reversed that rule: A3 keeps dependency proofs on, and skipping is A3p in wave 3.)
12. §9.1's diagnosis was half right: much of the regrowth was feature code appended with no size
    guard. The exact-pin ratchets would have caused conflicts; replaced by one ceiling check.

Second review, 2026-12-21. The third draft preserves non-transitive reload hashes in C2,
makes verification coverage observable, defers dependency proof reuse to A3p, keeps RC tracing
single-unit and adds request cancellation to D3. §8 reconciles sequencing and reserves the B7
soak. B3p stays experimental and B5 protects linker inputs from concurrent eviction.

Third review, 2026-12-21. D2 now covers eager initialization. E1 and E2 gate A3's state
inventory and dependency rollout. A3 binds paths and ownership to the cache and recomputes
grants. Release builds have a regression gate, B7 repeats B3's full integration suite in
module mode, and A3p moves to wave 3 with Phase 5.
