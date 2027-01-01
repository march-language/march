# Compiler speed: parallel delivery plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development
> (recommended) or superpowers:executing-plans to implement this plan package by package. A
> package is one or more PRs; write each PR's named test first, see it fail, then implement.

**Date:** 2026-12-21. Sixth draft (2026-12-22): the E1, E2 and C1 audits are folded in (§1, §3,
§4.1, §5, §6, §12), on top of the subagent assignments (§8) and three source reviews (§11).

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

## 1. Where the time goes

### 1.1 Measured 2026-12-21 (M0, E1, C1)

forgepm `e91544d`, `forge build`, March `3d2ea5ac`, quiet machine (load under 3), three runs each,
within 0.4 s of each other (M0):

| | wall |
|---|---|
| cold | 30.7 s |
| one-line body edit | 27.6 s |
| nothing changed | 0.4 s |

An edit costs 90% of a cold build. These are more than twice the 2026-12-03 figures below, on a
different compiler and a larger forgepm; M1's baseline-5 must say which of the two moved before
any package claims a saving against them.

What `forge build` runs (E1): `march check` over the 116 app files and `march --compile --opt 0
--hot-reload Forgepm …`, concurrently. Consequences:

- **Q1 does not change `forge build`**, which already passes `--opt 0`. Q1 pays on plain
  `march --compile` and `forge test`.
- **Every forgepm build is a hot-reload build**, because forgepm's `forge.toml` has a
  `[hot-reload]` section. Under hot reload the pre-mono prune, early DCE, `Hof_spec` and owned
  clones are off: 489,847 TIR nodes reach the optimiser against 232,025 without the flag, and the
  TIR window costs 1.7 times as much (C1). Refinement does not skip stdlib bodies (E1). B2a's
  per-function numbering is off for them, and so, as currently scoped, is the back-end lane's
  object reuse (decision 4).
- **Compile is now the longer of the two, by about 1.1×** (median walls 38.3 s and 34.5 s, under
  load; the two processes burn about the same CPU, and the compile's extra wall is clang). Both have
  to drop.

Shares, compiler-process CPU, warm (E1 §3; C1 for the TIR split):

| stage | `march check` | `march --compile` | packages |
|---|---|---|---|
| `resolve_imports`, once per listed file (116 calls) | **32.9%** | 0.9% | A8 |
| capability-row fixpoint, re-solved per module (`check_module_needs` Check 4) | **33.3%** | **27.0%** | A7 |
| inference (the rest of typecheck pass 2) | 6.4% | 6.3% | A3 |
| refinement | 18.3% | 20.4% | A2 |
| lowering, pre-opt pipeline, other check passes | 6.2% | | A4 |
| TIR passes (lower … opt, alloc-contract) | | 25% of wall | C2, C3 |
| CAS hash | | 1.5% | C2 |
| LLVM emission | | 15.0% (12.3% of wall) | B |
| clang (child process) | | 16.3% of wall | B |
| stdlib AST and env cache loads (hits) | 0.5% | 0.7% | none |

The largest two items in each column are neither inference nor the back end: they are one
fixpoint solved 60 to 96 times from nothing, and an import walk repeated per file. Neither appears
in the source plans. §4.1 adds packages for both.

### 1.2 The 2026-12-03 figures, kept for comparison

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

So on 2026-12-03 the check was the longer of the two. E1 found the compile longer by 2026-12-21
(§1.1); M1's baseline-5 confirms it on a quiet machine. Two things never depended on it:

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

Six lanes share the worker slots in §8. File ownership determines which assignments can overlap.

| lane | subject | owns |
|---|---|---|
| **M** | measurement | `scripts/compile-time-bench.sh`, baseline files |
| **A** | front end: check and typecheck | `lib/typecheck/`, `lib/refinecheck/`, the shadowing and typecheck regions of the driver |
| **B** | back end: emitter units and objects | `lib/tir/llvm_*.ml`, `lib/cas/`, `runtime/` registries, the emit, clang and link regions of the driver |
| **C** | whole-program TIR cost | `lib/tir/` passes other than `llvm_*` (their fresh-name counters included), the post-TIR key block of the driver until B5 starts |
| **D** | resident compiler | new `bin/serve.ml`, the driver's entry point, `forge/lib/cmd_build.ml` and `cmd_test.ml` |
| **E** | typecheck and ordering audits | the reports in `specs/plans/audits/`, scratch instrumentation only |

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
| 4 | Hot-reload builds and the back-end lane (new, from C1 and E1) | forgepm builds under `--hot-reload` every time, and the Global constraints and B2a leave hot-reload builds on whole-program numbering and the uncached path, so B5 and B7 as scoped do not reach forgepm. Recommendation: B-lane work proves itself on non-hot-reload builds first (`forge test`, `topology_app`, plain `--compile`); B4 adds hot reload as its own partition question once the node/patch identity rules (slot hashes, `dlsym` names) are written down for split units; meanwhile C3a cuts hot reload's TIR excess directly. The alternative, a dev build without hot reload when nothing is deploying, is a forge behaviour change for the forgepm owner to decide. **Decided 2026-12-23: the back-end lane supports hot deploys.** B3, B5 and B7 must work under `--hot-reload` (§13); the dev-build-without-hot-reload alternative is not taken. | B4, B5, B7 for forgepm |

`lld` is already used on Linux when `ld.lld` is on `PATH`; macOS is a measurement (B6), not a
decision. Of the source plans' later decisions, E2 settled two: dependency-ordered typechecking
needs no language change (A9 ships it as a user-visible change), and annotations at package
boundaries are not needed for layers (no public function's exported type depends on a call site in
another package; only 4 in-cycle functions in forgepm and conduit would need one). Dev-build
inlining and one resident process or two remain open.

Decision 1 matters less than this plan assumed: forgepm's check and compile both already hit the
stdlib typecheck cache (`no_shadowing = true`, E1 §3.2–3.3). It still matters for projects that
replace a stdlib module.

## 4. Wave 1: days 1–10

### Initial prerequisites (§8 lists what can overlap)

**Status, 2026-12-22.** Merged: B1 (#1614), B2a (#1616). Auto-merge armed: Q1 (#1617), B0
(#1618). Done: M0, and the three audits E1 (#1612), C1 (#1613) and E2 (#1615), whose reports are
under `specs/plans/audits/`. M1's harness is pushed and waits for Q1.

**Status, 2026-12-23.** Merged since: Q1 (#1617), B0 (#1618), the harness (#1646), A7 (#1640,
numbers in #1650), A8 (#1637), A9 (#1651), C3a (#1649), C3c (#1635). forgepm builds on March
`20aa1e03` (ForgePM/forgepm#107). §13 has the first measured comparison and the next phase.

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
- Expected: **nothing on forgepm.** E1 found forgepm's check and compile both hit the stdlib
  cache (`no_shadowing = true`); the 2–4.5 s of baseline-4 §13 no longer applies. A1 stays for
  projects that do replace a stdlib module (bastion's `Crypto` was the example), at low priority,
  and moves to wave 2.

**A2. The fixed refinement cost: re-measure, then decide.** Two todos cover it:
`2026-12-02-refinement-fixed-cost-per-compile.md` (profile: 0.40 s warm; `Refine_reflect.install`
146 ms, `Refine_term.analyze` 95 ms) and `2026-12-04-refine-check-fixed-cost-per-compile.md`.
Since then the 12-05 skip took programs with nothing to check to about 0.03 s.
- Do: re-profile on forgepm, where the skip does not apply. Caching the stdlib's share of the two
  segments saves at most 241 ms; the first todo calls the full fix a design change.
- Done: a number for forgepm and a go/no-go. If go, the cache lives under `~/.march/cas/`, not
  beside the VC cache under the cwd.
- E1 makes this larger than the fixed cost: refinement is 18% of forgepm's check and 20% of its
  compile. The check skips stdlib bodies (`refine_skip_stdlib_bodies`); the compile, under
  `--hot-reload`, does not. Add to the profile: what the compile's refinement spends on stdlib
  bodies, and why hot reload turns the skip off. If nothing a hot-reload build consumes needs the
  stdlib walk, letting the skip apply is its own PR with the refine oracle as guard.
- Done 2026-12-23 (`specs/progress/2026-12-23-refine-second-pass-reuse.md`): the pass runs twice
  on forgepm (bastion's late metric certificates), the VC cache answers every query on a warm
  edit, and the stdlib skip engages in neither command, so its share is 0.2 s per pass. Go on
  the fixed work instead: the stage went from 7.9 s to 4.7 s. Left: the second pass itself.

**A3a. What the check spends outside typecheck.** Done by E1 (§1.1): `resolve_imports` is a third
of the check (A8); lowering, the pre-opt pipeline and cap-static are 6.2% together.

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

**C1. TIR audit on forgepm.** Done (`specs/plans/audits/2026-12-21-tir-pass-audit.md`); its
ranking replaces C3's candidate list (§5).

**C2. The hash walks around `cas-hash`.** `Pipeline.hash_module`'s result is the post-TIR
artifact key and is always read, so it cannot be skipped. C1 measured three walks besides it, 6.5%
of TIR and 1.6% of forgepm's compile together: an unconditional pre-opt "RPC admission hashes"
walk (3.7%), the pre-opt fallback that hashes the same definitions again (1.9%), and `add_hdef`
(0.9%, `bin/main.ml` about 6538–6551). One table the first walk fills, `rpc_sig_hashes`, is
written and never read.
- Do: let `Pipeline.hash_module` retain the `Hash.hash_fn_def` result it computes
  (`pipeline.ml:165`) so `add_hdef` reads it; build the pre-opt tables only when the program
  contains a `remote_ref_hashes` call or an `__rpc_stub` function, or hot reload is on; let the
  fallback reuse the pre-opt walk's result; delete `rpc_sig_hashes`. Keep Merkle hashes for
  artifact keys and non-transitive hashes for slot identity. Preserve pre-opt fallbacks for
  eliminated functions, RPC stubs and remote constants.
- Note: forgepm builds under hot reload, so there only the reuse items pay, not the skipping.
- Guard: a leaf-only body edit in a non-inlined caller chain changes only the leaf reload slot
  while the caller's Merkle hash changes. Check `march query key` and `why-miss` against the old
  compiler, run `test_cas`, `test_cas_b7` and the RPC-constant test.
- Done 2026-12-24 (`specs/progress/2026-12-24-hash-walks-around-cas-hash.md`): the tables are
  built by `lib/cas/hash_tables.ml`, not at all without an RPC reader or hot reload, and from
  `hash_module`'s own hashes otherwise; a hot-reload build with no RPC reader also skips the
  pre-opt walk. forgepm: 0.27 s off the `forge build` compile, 0.77 s off the `forge test`
  compile. `MARCH_VERIFY_HASH_TABLES=1` runs the old walks beside the new path.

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

**E1, E2.** The typecheck and order-dependence audits (§5, lane E). Need M0. Done.

### 4.1 Added after the audits: the largest items, first

These come from E1 and C1 and are the largest single savings in the plan. None needs a cache, a
new store or a language change, so they go ahead of A3 and B5. Shares are of forgepm's run (E1, C1)
and are estimates until each PR's interleaved numbers exist.

**A7. Solve the capability-row fixpoint once, not once per module.** Lane A. Expected 27% of the
compile's and 33% of the check's CPU: the largest item in the plan.
- Today: `check_module_needs` (`typecheck_caps.ml`) creates `trans_closures = lazy
  (fn_transitive_capability_closures_tbl env)` per call (`:1023`), so every module with an import
  to judge solves `Cap_rows` over the whole program from nothing: 96 times in the check, 87 in the
  compile, about 0.11 s each on forgepm. The laziness only spares modules that import nothing.
- The catch: pass 2 checks modules one at a time and the capability tables grow as it goes, so a
  later module's answer can depend on functions recorded since an earlier solve. The memo must be
  keyed on the tables' contents (a generation counter bumped by every write to the tables the
  solver reads), or the solve made incremental over the functions added since the last one. A
  memo keyed on nothing is wrong.
- Step 1: count solves and table generations on forgepm and the stdlib's own check, to learn how
  many distinct generations the 96 solves see. If most see the same tables, a generation memo
  takes nearly all the saving; if every solve sees new functions, go incremental.
- Test first: a fixture whose second module's verdict depends on a function the first module's
  check added (a memo with a stale generation must fail it). Then `scripts/types-oracle.sh`, the
  error corpus, `run_cap_conformance`, `run_authority`, `run_dep_grants` and `run_captures`
  unchanged.
- Files: `lib/typecheck/typecheck_caps.ml` and the table writers in `typecheck_env.ml`. Collides
  with A6 (grant checks out of `typecheck.ml`) only if both touch the grant callers; land A6 first
  or after, not concurrently.

**A8. Resolve imports once per check, not once per listed file.** Lane A. Expected about 33% of
`march check`; the compile calls it once already.
- Today: `run_check_cmd` calls `resolve_imports` for each of the 116 listed files
  (`bin/main.ml:8128`), and each call auto-discovers the whole search path with dedup tables
  scoped to that call; a dedup pass afterwards (`:8148`) drops the duplicate modules.
- Do: resolve the whole file list in one resolver call, or share the resolver's per-path parse
  cache across the calls. Keep each file's resolve errors attributed as today, and keep the
  dedup's first-occurrence rule.
- Test first: a check over several files sharing a dependency calls the parse of that
  dependency once (count it), with output and exit code unchanged. Guard: D1's differential
  (`march check` over `test/errors`, `test_reports`, `stdlib_march`, the forge suite).
- Order: D1 PR 2 moves `run_check_cmd`. Land A8 before D1 PR 2 if it is ready, otherwise after,
  in `bin/cmd_check.ml`; never both open.

**A9. Dependency-ordered typechecking as the default** (E2 §7). Lane A. A correctness change with
a speed dependent: A3 PR 4 needs it.
- Do: order modules by the complete reference graph in strongly connected groups (the scratch
  switch's mode), reconcile a group's placeholders with their definitions at the group boundary
  (or unify a pinned placeholder with an instance of the definition's scheme in
  `reconcile_qkey`), and drop the stale qualified placeholder keys.
- User-visible: 30 public functions get a more specific type (8 in the stdlib, 22 in forgepm's
  program, among them bastion's `CSRF.tag` family), and a program that passed one a wrong argument
  stops compiling with an ordinary type mismatch. CHANGELOG under `### Changed`.
- Test: E2's eight fixtures under `test/typecheck_order/`, the types oracle (identical after
  type-variable renumbering), the error corpus, and forgepm with its dependencies checking clean.
- Seven forgepm functions lose a monomorphisation suffix, so the IR oracle moves on any program
  that uses the affected functions; review that diff as the change's own evidence.

**C3a. Prune before Perceus under hot reload** (C1 candidate 1). Lane C. Expected about 8% of
forgepm's compile.
- Today hot reload turns off the pre-mono prune and early DCE, so Borrow, Perceus and Drop run
  on 490k nodes; Drop adds 4,850 drop functions and the first optimiser DCE then removes 13,246
  of 19,752 functions.
- Do: run a reachability prune under hot reload with the roots the first `Dce.run` uses plus the
  slot functions, before Borrow. `Hof_spec` and owned clones stay off.
- Guard: the kept set must be the same in a node build and its `--compile-so` patch; the two-node
  hot-deploy scenarios are the real test, plus `test_cas`. `Single_use_inline` counts references,
  so the IR may move; bench `list_ops` and `tree_transform` at `--opt 2`.

**C3b. The optimiser's changed-function worklist** (C1 candidates 2 and 3). Lane C. Up to about
3% of the compile at identical output.
- **Done 2026-12-28** (`specs/progress/2026-12-28-opt-remembers-settled-functions.md`), as a memory
  keyed on each function's value instead of a changed set, together with a DCE that is no longer
  quadratic in a body's length. The "later, separately" items below are still open, and are worth
  little now: rounds 4 and 5 cost 0.15 and 0.12 s on forgepm. The dev-build profile that replaces C1's
  numbers is `specs/plans/audits/2026-12-28-tir-dev-build-profile.md`.
- Do: carry the set of functions changed in the previous round; the per-function passes
  (`Join_points`, `Known_call`, `Cprop`, `Fold`, `Simplify`, `Fusion.run_struct`) visit only
  those; skip `Dce.run`'s reachability after a round in which no inliner changed anything; keep
  `Single_use_inline`'s reference counts and the impure set between rounds, adjusted for changed
  functions.
- Guard: the IR oracle at zero diff (the output must not move).
- Later, separately: let `Fold` see through a `let`-bound literal `Cprop` just substituted, or cap
  dev builds at three rounds. Both move IR, so each is its own PR with bench numbers.

**C3c. Index `Alloc_contract.check`'s declarations** (C1 candidate 6). Lane C, a small first PR.
2.6% of TIR, 0.7% of the compile.
- `decl_of` scans the program-wide declaration list for each emitted function, twice: about
  6,000 lookups over 12,000 entries on forgepm. Index by base name once, keeping
  `List.find_opt`'s first-match rule for duplicate base names. Guard: the IR oracle at zero diff.

**C3d. Hot-reload tables from one serialisation** (C1 candidate 4). Lane C, after C2. Dev builds
have no hot-reload tables since 2026-12-28, so this now concerns release builds only. 2.4% of
forgepm's compile, hot-reload builds only: `hr_slot_hashes` and `hr_canon_type_sigs` serialise each
function again in canonical form. Guard: two-node deploy scenarios and `test_cas`.

Not now: Borrow as a worklist (C1 candidate 7, 1.7%): a missed revisit is a use-after-free or a
leak, so it waits for Phase 6 and needs ASAN.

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
- Done 2026-12-24 (`specs/progress/2026-12-24-units-by-provenance.md`): `MARCH_UNITS=provenance`,
  two units (the program's, which is the shared one, and the stdlib's). M2 under `provenance`:
  each of its three edits changes one unit of two, the program's; the stdlib's unit text is the
  base build's. M2's `module` pins are B2b's, unchanged. On forgepm the stdlib's unit is 17% of the
  IR, so two units take about a quarter off clang; the balance comes with B7.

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
- Done 2026-12-25 (`specs/progress/2026-12-25-object-store.md`), keyed on the unit's IR text, so
  every unit was still emitted.
- Emission skipped 2026-12-26 (`specs/progress/2026-12-26-emit-skip.md`): a record per unit under
  a key computed before emission. forgepm body edit, 8 units: 7 not emitted, `llvm-emit` 5.9 s to
  3.3 s, back end 8.4 s to 5.6 s (medians of 5 alternating runs). A type edit leaves none out.
  `module` against the size split, measured again: equal on wall time, so the default stays.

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
- **Status, 2026-12-26: done in one change, on by default**, with a narrower scope than the PRs
  below: one layer for all dependencies, built by a forked child so a build that makes the layer
  and one that finds it run the same code, a verify mode, no proof reuse, the stdlib cache left
  in place. A re-measure after A7, A8 and A9 put the dependencies' share of pass 2 at 1.9 to 2.0 s
  in each of the check and the compile. `specs/progress/2026-12-26-typecheck-dependency-layer.md`,
  `specs/features/typecheck-layer.md`. The bullets below are the plan as written.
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
- Worth re-deciding after A7. E1: a dependency layer removes the dependencies' share of pass 2,
  about 13% of a run today, of which 72% is the fixpoint A7 removes anyway. After A7 a layer saves
  about 3.7% of a run (1.2 s of 32 s CPU on forgepm). Hold A3 at PR 1 until A7 lands and M1
  re-measures; then go ahead only if the remaining inference share justifies PRs 2–6.
- PR 2 requires E1 (§4 of its report has the inventory: `Typecheck.env` has 94 fields, 48 of
  them mutable containers; 65 module-level cells in `lib/typecheck/`; 179 entries in all, of
  which 61 restore, 18 recompute, 11 invalidate, 89 need nothing). Specify copy, share or reset for
  all 48 mutable `env` fields and restore, recompute or invalidate for every observable side
  table and counter. Test inventory coverage. The LSP's `derive` omits three of the 48
  (`import_idx`, `net_dest_params`, `deferred_check4`). `Refine_msg` is filled by desugar, not by
  typechecking, so it belongs with the desugared-AST cache, not the layer. The stdlib env is not
  yet a closed layer (E1 §5 item 2), and its cache lives in `~/.cache/march` with no trim; PR 3
  moves it under `~/.march/cas/`.
  Include `Typecheck._counter`, `_record_names`, the span-keyed type map, and `Json_dispatch`
  decoder and schema decisions. Restore or recompute required entries after resets and before
  lowering. Round-trip mutable state per use and reject layers with incomplete state.
- PR 3: replace the existing stdlib cache without changing behavior.
- PR 4 requires A9 merged. Enable dependency layers behind `MARCH_TYPECHECK_LAYERS=1`. Build
  each layer in dependency order with group-boundary reconciliation, and refuse to cache it,
  falling back to whole-program checking of that package, when (E2 §7): an exported scheme still
  has a free unquantified type variable (bastion's `JS.add_event_listener` and the stdlib's
  `JsonStream.each_typed` today); a placeholder was pinned from outside its own group; a group
  spans two packages; or the package references a module outside itself and its declared
  dependencies. Treat the layer's schemes as declared types in the dependent's check.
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
- Expected: superseded. The incremental plan's typecheck 6.5 s → 2–2.5 s assumed inference
  dominated; E1 found the fixpoint does. About 13% of a run before A7, about 4% after.

**A4. The check's remaining passes.** E1 puts lowering, the pre-opt pipeline and cap-static at
6.2% of the check together; not worth a package until A7 and A8 have landed and M1 re-measures.

**A5. Undeclared stdlib replacement warns** (decision 1, second half), with `specs/lang/` updated
and `scripts/gen-lang-docs.py` rerun.

### Lane C

**C3. C1's ranked candidates** are now C3a–C3d in §4.1, with Borrow as a worklist deferred to
Phase 6. Each is its own PR with `bench/` run-time numbers beside the compile-time ones. C1's
corrections to Phase 6 (its §"Contradictions") go to the incremental plan when Phase 6 is
re-planned: Mono reads "exactly one non-stdlib impl exists", which its key lacks, and not the
collision set; Borrow's unit is the module; the costly DCE is the optimiser's, not the three
from-root ones.

### Lane D

**D3 is replaced (2026-12-29)** by `specs/plans/2026-12-29-resident-compiler-plan.md`: overlapping the
proofs with code generation is done, two experiments found that disk does as well as memory, and the
server is dropped. The text below is kept as a record.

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

C1 is the third audit. All three are done; §12 records what each changed in this plan.

## 6. Gate after wave 2

Re-measure with M1. What the audits and the landed PRs support (forgepm shares from E1 and C1,
2026-12-21, under load; forgepm's quiet-machine edit is 27.6 s):

| package | saving | applies to | basis |
|---|---|---|---|
| Q1 | `topology_app` leaf edit 16.7 → 8.9 s CPU; none on `forge build` | plain `march --compile`, `forge test` | #1617's interleaved runs |
| A7 | 27% of the compile's CPU, 33% of the check's | check and compile | E1, measured share; the fixpoint's generations not yet counted |
| A8 | 33% of the check | check | E1, measured share |
| A2 | up to 18–20% if the compile's stdlib-body walk can be skipped under hot reload; otherwise at most 0.24 s | compile; check | E1 share; 12-03 profile |
| C3a | about 8% of the compile | hot-reload compile | C1, estimate from the window excess |
| C3b, C3c, C3d, C2 | about 3%, 0.7%, 2.4%, 1.6% of the compile | compile | C1, measured shares |
| A1 | nothing on forgepm | projects replacing a stdlib module | E1: forgepm already hits the cache |
| A3 | about 13% of a run before A7, about 4% after; proof passes not reduced until A3p | check and compile | E1 |
| B7 | clang ~6 s → ~0.3 s, on non-hot-reload builds | compile | incremental plan, estimate; decision 4 for forgepm |
| D3 | ~1–2 s | every build | incremental plan, estimate |

Because the check and the compile run side by side, `forge build` gains only what brings the
longer one down: A7 cuts both, A8 only the check, the C3 items and B7 only the compile. Credit
only the observed wall-time reduction. Re-estimate B7 with the measured partition and link costs.

Then decide: whether A3 goes past PR 1 (§5); whether Phases 4–6 go ahead as written, with C1's
corrections to Phase 6; and whether S4–S7 of the precompiled-stdlib plan are still wanted for cold
starts once the server holds the stdlib warm. E2 settled the language decisions Phase 4 needed:
dependency order needs no language change, and package-boundary annotations are not needed.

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
| Day 1 | M0 is complete. Queue M1 harness preparation, B0, B1 and B2a. Resolve decision 2 before landing Q1. |
| Remainder of week 1 | After Q1, start D1 and integrate M1. Capture M2 pins. Start A7, A8 (around D1 PR 2), C3c and C2; A9 in parallel. |
| Weeks 2–4 | Finish wave 1, then C3a, C3b, C3d, A2's hot-reload question, B2b through B5 and D3 as prerequisites land. A3 past PR 1 only after the §5 re-decision. B3p and B6 are independent experiments. |
| Week 5 | Finish B7 and start the soak with both the oracle corpus and B3's full module-mode suite. A3 can start its own soak once PR 5 lands. |
| Week 6 or later | Reserve seven full green days for B7 after its verifier lands. Finish both soaks, switch eligible defaults independently, re-measure and hold the §6 gate. |

Hard dependencies:
- Decision 2 before Q1. Q1 before M1 integration and D1. Decision 1 and D1 before A1.
  M0 before M1's forgepm runs, A2's forgepm profile, A3a, C1, E1, E2 and every expected figure.
- B2b after B1. M2 baseline before accepting B2b or B4. B3 needs B0 and B1. B3p and B4 need
  B3. B5 needs decision 3, B2a, B2b, B3, B4 and C2 merged. B7 needs B5 and M2 targets met.
  B3's complete integration suite must pass in module mode throughout B7's soak. B2a, B2b,
  B3 and B7 each require the release gate.
- E1 before A3 PR 2. A9 before A3 PR 4. A7 and M1's re-measure before A3 PR 2 starts. A4
  needs A7, A8 and a re-measure. A3p follows A3 in wave 3 alongside Phase 5.
- A8 and D1 PR 2 never open together (both edit `run_check_cmd`). A7 and A6 never open
  together. C3d after C2. C3a, C3b and C3c each regenerate nothing in `test/snapshots/` unless
  their IR moves; if it does, one such PR at a time (§2). Decision 4 before B4 includes
  hot-reload partitions.
- D2 follows D1. D3 requires D2's eager initialization audit and passing fork tests.
  Parent layer reuse also requires A3's layer interface.
- Each soak starts only when its verifier demonstrates both paths and catches the seeded fault.
  Move the gate if either soak slips. No calendar deadline shortens a soak.

### 8.1 Dispatching subagents

Use one coordinator and up to three concurrent workers on a four-slot runner. The coordinator
owns the integration branch, Q1, M2, shared test registration, the benchmark calendar and the
rollout evidence. Four assignments in a batch form a queue. Start the first three ready ones
and dispatch the fourth when a slot opens. With a fifth slot all four can run together.
Refill from later batches whenever the hard dependencies above and file ownership allow.
Leave a slot free for independent review when a patch is ready.

Before dispatch, record the base SHA, worktree path, branch, owned files, prerequisites and
expected evidence for each assignment. Give each worker a separate worktree on a
`codex/compiler-speed-<package>` branch from the approved base, a private Dune build directory,
HOME, project cache and editable corpus copy. Pin the compiler, stdlib and fixture revisions.
Supply the current plan path separately if the base predates this document.

**Worker prompt.** Send this block plus one row below, filling in the bracketed values.

> Implement [package or PR] from [plan path] at [base SHA] in [worktree] on [branch].
> Follow the package tests and global constraints. Other workers are active. Stay within the
> assigned files and package-specific tests and progress notes. Preserve others' changes.
> Send shared-file edits to the coordinator as a proposed patch. Report missing dependencies
> and collisions before expanding scope. For implementation, show the named regression failing
> first, or prove a motion guard red with a temporary perturbation. For audits, provide a
> reproducible procedure and evidence. Reserve timing runs with the coordinator. Return the
> diff or commit IDs, changed files, commands, red and green results, outstanding risks and
> the next dependency unlocked. Leave integration and publication to the coordinator.

### 8.2 Assignment queue

| Batch | Owner and files | Assignment prompt |
|---|---|---|
| 1 | M1 · `scripts/compile-time-bench.sh`, baseline-5 | Carry M0's recorded forgepm and lock revisions into the baseline. Keep the standalone conduit failure separate. Prepare the edit recipes and failed-build test. Reconcile Q1 before measuring check versus compile. |
| 1 | B0 · function registry in `runtime/march_runtime.c` and C tests | Implement and test multi-table lookup and exclusive bounds. Preserve single-unit RC tracing. Hand the trace assertion to B3. |
| 1 | B1 · `llvm_toplevel.ml`, `llvm_ctx.ml` and extracted emitter files | Extract the three one-unit stages. Prove byte identity and return the interface B2b and B3 will consume. |
| 1 | B2a · fresh-name sites in non-LLVM TIR passes, `test_fresh_names.ml`, snapshots | Take the temporary lane C counter and snapshot assignment. Localize dev counters, isolate any snapshot changes and demonstrate release invariance. |
| 2 | D1 · driver extraction files, differential and file-budget scripts | After Q1, prove the command differential, then deliver §4's three PRs in order. Return a map of the moved helpers for A1 and D2. |
| 2 | E1 · done, `specs/plans/audits/2026-12-21-typecheck-audit.md` (#1612) | Done 2026-12-21. Its findings are A7, A8, the A2 hot-reload question and A3's re-scoping. |
| 2 | E2 · done, `specs/plans/audits/2026-12-21-typecheck-order-audit.md` (#1615) | Done 2026-12-21. Its findings are A9 and A3 PR 4's fallback rule. |
| 2 | C1 · done, `specs/plans/audits/2026-12-21-tir-pass-audit.md` (#1613) | Done 2026-12-21. Its findings are C2's rescoping, C3a–C3d and decision 4. |
| 5 | A1 · shadowing in `cmd_check.ml`, `driver_common.ml` and compile's stdlib selection | After decision 1 and D1, reproduce the miss first. Report a failed reproduction before changing semantics. Test replacements, JIT and cache equivalence. |
| 3 | B2b · LLVM naming sites in §5 | After B1 and M2's baseline, localize dev numbering. Return unit counts, validity, determinism and release results. Coordinate pin changes with M2. |
| 3 | C2 · post-TIR hash block and `lib/cas/pipeline.ml` | Time the duplicate work separately. Preserve reload and RPC semantics. Return measured justification, regression results and the block handoff to B5. |
| 3 | D2 · driver entry, request initialization and `lib/refine/solver.ml` | After D1, inventory eager reads and run the solver-limit fork matrix. Deliver the initialization contract and tests to D3. |
| 4 | A7 · `lib/typecheck/typecheck_caps.ml`, table writers in `typecheck_env.ml` | Count fixpoint solves and table generations on forgepm first. Write the stale-generation fixture and see it fail with a naive memo. Memo by generation or solve incrementally. Return the cap and type suites and the types oracle unchanged, and interleaved check and compile numbers. |
| 4 | A8 · `run_check_cmd`'s resolve loop (or `bin/cmd_check.ml` after D1 PR 2), `lib/resolver/` | Confirm D1 PR 2 is not open. Count per-dependency parses in a multi-file check, then resolve once. Return D1's differential unchanged and interleaved check numbers. |
| 4 | C3c · `Alloc_contract` | Index declarations by base name, first match kept. Return the IR oracle at zero diff and the window's before/after share. |
| 4 | A9 · typecheck ordering in `lib/typecheck/typecheck_reorder.ml` and `reconcile_qkey` (`typecheck.ml`), E2's fixtures | Promote the scratch switch's mode 2 to the default. Return the fixtures, the types oracle after renumbering, the error corpus, forgepm and dependencies checking clean, the IR diff and a CHANGELOG entry. |

### 8.3 Integration checkpoints

1. **Before parallel edits**, reserve shared files by region. Only the coordinator edits common
   runner lists, CI wiring, shared Dune stanzas and the changelog on integration. Apply each
   worker's proposed wiring to its test worktree before validation. Keep D1's extraction
   exclusive in the driver. After D1, A1, C2 and D2 can edit their assigned regions on separate
   branches. Serialize their merges and rerun the affected guards after each.
2. **Before collecting timings**, pause other builds, tests and profiling on that host. Use
   interleaved runs from pinned revisions in one session. Keep M1's baseline free of changes
   under measurement. Capture M2's pre-change counts on the untouched reference before merging
   counter changes. Reserve separate windows for A2, A7, A8, C2 and the C3 items (E1, C1 and A3a are done).
3. **Before each merge**, assign an independent reviewer the base SHA, patch and package gates.
   Check scope, negative-test evidence, cache isolation and release behavior. Resolve findings,
   update onto the integration tip and rerun affected tests there. Record the resulting SHA and
   evidence. A worker finishing its branch does not satisfy a downstream merge prerequisite.
4. **After the first three batches**, dispatch remaining ready packages by the same rules.
   Run A3 PRs 1–6 in order with the E1 and E2 gates. Keep B3 → B4 → B5 → B7 in order, with
   B3p experimental on a separate branch. Serialize overlapping emitter edits with B2b.
   D3 follows D2 and waits for A3's interface before parent layer reuse. A2, A3a, A6, C3 and
   B6 can fill free slots subject to their package constraints. Track the two seven-day soaks
   independently and apply §6 only after both pass.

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

## 12. What the audits changed (2026-12-22)

The three lane-E audits, each with its own report under `specs/plans/audits/`, measured forgepm
at `e91544d` on `origin/main` `ab4245abc`, under load averages of 13 to 58. Their seconds are not a
baseline; their shares and counts are what this draft uses.

**E1, typecheck and check path** (`2026-12-21-typecheck-audit.md`, #1612).
- The compile, not the check, is now the longer side of `forge build`, by about 1.1× (§1.1).
- Inference is 6–7% of a run. 76–81% of typecheck time is one capability-row fixpoint solved
  per module from nothing: new package A7, the largest saving in the plan.
- A third of `march check` is `resolve_imports` repeated per listed file: new package A8.
- forgepm already hits the stdlib typecheck cache, so A1 saves nothing there (§3, §4).
- A3's dependency layer is worth about 13% of a run, about 4% after A7, not the incremental
  plan's 6.5 s → 2–2.5 s; A3 holds at PR 1 until A7 lands (§5).
- The state inventory A3 PR 2 needs exists (94 `env` fields, 48 mutable; 179 entries with a
  replay policy each). `Refine_msg` is desugar's, not typecheck's. The stdlib cache sits outside
  `~/.march/cas/` with no trim.
- Refinement is 18–20% of both runs, and the compile does not skip stdlib bodies under hot
  reload: added to A2.

**E2, typecheck order** (`2026-12-21-typecheck-order-audit.md`, #1615).
- Dependency-ordered checking changes no program's acceptance or diagnostics in any corpus,
  and makes 30 over-general public functions specific. It needs no language change: new package
  A9, user-visible, ahead of A3 PR 4.
- A3 PR 4's fallback rule is now concrete (§5).
- Package-boundary annotations are not needed for layers; only 4 in-cycle functions in forgepm
  and conduit would need one.
- Root cause: a placeholder for a public function used before its module is checked is rebound
  to the definition's type, never unified with it, so an ill-typed call through it is accepted.
  A9 fixes that as a correctness bug.

**C1, TIR passes** (`2026-12-21-tir-pass-audit.md`, #1613).
- Every forgepm build is a hot-reload build, which turns off pruning and doubles the TIR the
  optimiser sees. That puts forgepm outside B2a's per-function numbering and, as scoped, outside
  B5 and B7: decision 4.
- TIR is 25% of forgepm's compile under hot reload, 17% without; inference plus refinement is
  47–57%.
- Ranked candidates are C3a–C3d (§4.1). The optimiser runs all five rounds and has not converged
  on forgepm; rounds 4–5 change 3 and 1 functions of 5,641.
- C2 named the smallest of three hash walks; it is re-scoped to all three, plus a dead table.
- Phase 6 needs three corrections before it is re-planned (§5, C3).

## 13. Next phase (2026-12-23): measured after A7, A8 and C3c

### 13.1 The measurement

forgepm through `scripts/compile-time-bench.sh --corpus forgepm --opt default`, March
`3d2ea5ac` (the 21 December baseline, forgepm `6379f35`) against `20aa1e03` (forgepm `8b3ca15`;
the two forgepm commits differ in two files and silo, none of them a file the harness edits).
Three rounds, the two compilers alternating, on a 4-core x86-64 Linux cloud machine with load
about 1.0. Rows: `bench/results/2026-12-23-compile-time-x86_64-forgepm-3d2ea5ac-vs-20aa1e03.tsv`.
These seconds are not comparable with the 27.6 s quiet-machine edit of §1; the ratios are.
`20aa1e03` has A7, A8, C3c, Q1, B0, B1 and B2a. It does not have A9 or C3a.

Medians of 3 (CPU seconds for one compiler call; wall for `forge build`):

| scenario | step | `3d2ea5ac` | `20aa1e03` | change |
|---|---|---|---|---|
| body edit | `forge build` wall | 80.9 | 64.1 | −21% |
| body edit | check | 53.9 | 23.1 | −57% |
| body edit | compile | 80.6 | 63.8 | −21% |
| body edit | `forge test` compile | 97.6 | 61.8 | −37% |
| type edit | `forge build` wall | 75.0 | 61.1 | −19% |
| type edit | check | 52.5 | 22.0 | −58% |
| type edit | `forge test` compile | 100.8 | 55.8 | −45% |
| cold | `forge build` wall | 98.2 | 93.1 | −5% |
| cold | check | 57.1 | 29.4 | −49% |
| cold | `forge test` compile | 106.7 | 89.0 | −17% |
| no change | `forge build` wall | 0.5 | 0.5 | none |

The compile's stages on a body edit under `forge build` (median seconds between `--timings`
stamps; the check runs beside it, so these are wall-clock on a shared machine):

| stage | `3d2ea5ac` | `20aa1e03` | share of `20aa1e03` |
|---|---|---|---|
| clang | 14.6 | 13.7 | 22% |
| refine | 11.0 | 12.4 | 20% |
| llvm-emit | 10.5 | 10.0 | 16% |
| opt | 6.3 | 6.4 | 10% |
| perceus + drop | 5.8 | 6.1 | 10% |
| infer | 25.1 | 5.7 | 9% |
| cas-hash | 1.3 | 3.2 | 5% |
| lower, mono, fusion, defun, escape | 5.0 | 4.5 | 7% |
| alloc-contract | 0.6 | 0.0 | 0% |

What it shows:
- A7 did what E1 predicted: inference 25.1 → 5.7 s in the compile, 43.5 → 7.3 s in the
  `forge test` compile. The check more than halved (A7 and A8).
- `forge build`'s wall time follows the compile, which fell only 21%: the back end (clang and
  llvm-emit, 38%) and refinement (20%) are untouched.
- Refinement is now the largest front-end stage and no merged package has reduced it.
- Two regressions, both absent from the 21 December baseline:
  - `cas-hash` 1.3 → 3.2 s on every compile (also 0.9 → 2.7 s under `forge test`).
  - Cold `clang` 20.0 → 35.7 s (`forge test`: 23.0 → 41.9 s as a mean). A warm edit's clang
    is unchanged, so the extra is paid once per cold cache: most likely the runtime compile.

### 13.2 Decisions taken 2026-12-23

- **Decision 4: support hot deploys.** The back-end lane (B3, B5, B7) must work for hot-reload
  builds, since forgepm always builds that way. This replaces the earlier recommendation to prove
  the lane on non-hot-reload builds only. The node/patch identity rules for split units (slot
  hashes, `dlsym` names, `--compile-so` patches) are part of B3's design, not a later question.
- **`forge build` keeps its separate check beside the compile, for now.** Both run the full
  inference and refinement. It costs no wall time on four or more cores; it doubles front-end
  CPU. Revisit when the resident compiler (lane D) can share one front end.

### 13.3 First wave (started 2026-12-23, one session each)

| package | what | expected on a forgepm body edit |
|---|---|---|
| R1 | Bisect `3d2ea5ac..20aa1e03` for the `cas-hash` regression and fix it | about −2 s |
| R2 | Bisect the cold `clang` regression and fix or reduce it | none on edits; about −16 s per cold build |
| A2 | Profile the compile's refinement (stdlib, dependency and project bodies; solver against OCaml side; VC-cache hits), then take the largest saving that keeps every diagnostic | up to −12 s; the split is not measured yet |
| B3, B3p | More than one unit behind `MARCH_UNITS` (default `1`, byte-identical IR), then parallel `clang -c`; designed for hot-reload builds | clang 13.7 s → perhaps 5 s on four cores (estimate) |

R1 and R2 go first in merge order: they restore the baseline the other packages are measured
against.

### 13.4 Second wave (after the first reports)

- **B5, the object store**, now scoped to include hot-reload builds: skips emit and clang for
  unchanged units, so it addresses the 24 s back end on an edit. Needs B3, B4 and C2.
- **An emit audit.** `llvm-emit` is 10 s and no package covers it. One session, as E1 and C1
  did for typecheck and TIR: where the time goes, and whether emission can run per unit.
- **C3b and C3d**: the optimiser worklist (about 3%) and the hot-reload tables (2.4%).
- **A3 stays at PR 1.** Inference is 5.7 s; cached dependency layers would recover little.
- **Measurement.** Rerun §13.1 on a `main` that has A9 and C3a. Add `--timings` to
  `march check` (`specs/todos/2026-12-21-march-check-has-no-timings.md`) so the check gets
  stage numbers.

### 13.5 Found along the way

- forge's dependency tree hash depends on the extracting platform: registry tarballs published
  from macOS carry AppleDouble `._*` entries, which GNU tar extracts as files and macOS's tar
  does not. A lock written on Linux does not verify on macOS and the reverse
  (ForgePM/forgepm#108 has the evidence). A fix in forge is in progress.
- `Uri.URI`'s `Option(String)` fields (#1625, #1630) broke forgepm and silo 0.1.0; fixed in
  ForgePM/forgepm#107 and silo 0.1.1.

