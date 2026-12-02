# Incremental compiler — plan

**Date:** 2026-12-02. Second draft, after an independent source-checked review found five blockers
in the first (§11).
**Status:** proposed. Phase 0 is under way. A resident compiler is accepted (maintainer,
2026-12-02). Open decisions in §9.
**Umbrella for:** `specs/plans/precompiled-stdlib-plan.md` (shared groundwork, and Phase 8) and
the parent plan's B6 / memo layer (`specs/plans/incremental-codegen-cas-plan.md` §12, §17).
**Numbers:** `specs/plans/incremental-codegen-cas-baseline-4.md` §12–§15. Line anchors are from
2026-12-02.

## 1. Target

**A body-only edit to one function in a forgepm-sized app compiles in under 1 s**, from saving the
file to a linked binary (or the first test running), with a warm resident compiler, at `--opt 0`.

| edit | target (warm) |
|---|---|
| body-only change inside one function | **< 1 s** |
| signature change (dependents re-checked) | < 3 s |
| type layout change (a field added to a widely used record) | < 5 s |
| first build after the resident compiler starts | no worse than today's cold build |
| `--opt 2` release build | unchanged: whole-program, as today |

"forgepm-sized": ~80 000 lines across the app and its dependencies, plus the stdlib.

**Milestones on the way** (forgepm, one-line edit; estimates until measured):

| after | per edit | risk |
|---|---|---|
| today, with March #1390 and the package renames | ~38 s | measured |
| Phase 0 | ~22 s | low |
| Phases 1–3 | ~10 s | low to medium: coarse caches, sound by construction or by verify mode |
| Phases 4–6 | < 1 s | high: they change how the typechecker and every TIR pass are driven |

The first three phases need no change to what the language means. The last three do (§4, Phase 4).

## 2. Why this needs a different architecture

forgepm after Phase 0's fixes, per one-line edit (baseline-4 §14; §10 below):

| stage | time | works over |
|---|---|---|
| load stdlib env, resolve imports, link the program's declarations | ~1 s | everything |
| typecheck (stdlib from cache) | ~6.5 s | the app and every dependency |
| refinement and the other proof passes | ~1.6 s | the whole program; ~0.7 s is a fixed cost |
| TIR passes, including a whole-program hash | ~6 s | all ~3 500 functions |
| LLVM emission | ~2 s | 25 MB of IR |
| clang `-O0` | ~6 s | the whole program |
| link | 0.1–0.3 s | the whole binary |

Every stage but the link scales with the **program**, not the **edit**. Faster passes help, but
sub-second needs ~25×. Two measured dead ends: `--no-opt` saves nothing in total, and the linker
is already cheap.

So each stage has to do work proportional to the edit, and no stage may **load** whole-program
state per build (reading the cached stdlib typecheck environment alone takes 0.4 s). That needs a
resident compiler, and incremental work with **early cutoff**: recompute the edited piece, and
if its outward-facing result didn't change, stop.

## 3. Architecture

```
forge build / test / run / watch ──► march serve (one per project root, compiler identity, environment digest)
                                       │ parent: warm, incremental state
                                       │   file cache            per file, by content                     (#1390)
                                       │   package typecheck     stdlib and dependencies as closed layers  (Phase 2)
                                       │   module typecheck      per module SCC, by source + interfaces    (Phase 4)
                                       │   proof passes          per function                              (Phase 5)
                                       │   function TIR          per call SCC, by body + summaries         (Phase 6)
                                       │ forked child: every stage not yet incremental, on a copy of the parent's state
                                       └► unit objects on disk, per module, by IR text (Phase 1) ─► link (lld)
```

**The fork model is permanent, not a stepping stone.** The parent holds whatever is incremental
so far; each build forks a child that runs the remaining whole-program stages on a copy-on-write
image of that state, then exits. Nothing a child does can leak into the next build. As phases
land, work moves from the child to the parent, each move behind a state audit.

**Coarse on-disk caches come before the server.** Per-module objects (Phase 1) and a cached
dependency typecheck layer (Phase 2) work in today's one-shot mode. They are about half the
saving, and none of the server's risk.

**One pipeline, two modes.** A release build is the same pipeline with the caches off and
whole-program optimisation on. CI runs both.

### 3.1 What makes the process hard to keep resident (baseline-4 §15)

- 171 `Sys.getenv` reads of 96 variables. Many test only "is it set", OCaml has no `unsetenv`,
  and two are read at module initialisation (`typecheck.ml:13719`, `capture.ml:29`).
- 149 `exit` calls in `bin/main.ml` and about 20 inside passes.
- 169 module-level tables or refs in `lib/tir`, `lib/typecheck`, `lib/desugar`; about 176 more in
  `lib/refinecheck`; 103 flag refs in `bin/flags.ml`.
- `Typecheck.env` has about 91 fields, 44 mutable. Layers share mutable type-variable cells: a
  live environment once let a user's check link a stdlib annotation and change the emitted code,
  which is why the cached stdlib environment is Marshal round-tripped (`bin/main.ml:405-412`).
- z3 is a lazily spawned child process with an `at_exit` reaper (`lib/refine/refine.ml:28-38`).

Under fork, all of that is harmless **in the child**. Each item becomes real work only when its
stage moves into the parent.

## 4. Phases

### Phase 0 — cheap fixes (in progress)

March #1390 (done); forge's check cache for warning-only results; folding the check into the
compile; the fixed ~0.7 s refinement cost; the stdlib-module shadowing rule
(`specs/todos/2026-12-02-stdlib-shadowing-disables-typecheck-cache.md`), which later phases depend
on, because a project that shadows a stdlib module can't use any cached stdlib state; and a
forgepm corpus in `scripts/compile-time-bench.sh` with the edit kinds of §1.

**Expected:** ~38 s → ~22 s.

### Phase 1 — per-module objects on disk (no server needed)

- The precompiled-stdlib plan's S2 (emitter units) and S3 (objects keyed on a unit's IR text),
  with **one unit per source module** for app and dependency code.
- **Per-unit numbering is the make-or-break item.** Measured on forgepm (baseline-4 §15): a body
  edit changes the text of 158 of 167 units today, and of 4 once locals, labels and numbered
  globals are per unit. A literal edit changes 1.
- **Who owns code that belongs to no one module.** Specialisations demanded by several modules,
  `__drop$<ty>` glue, `$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*`: emitted `linkonce_odr`
  in **each unit that demands them**. Assigning them to the generic's home unit would change that
  unit's text whenever another module adds a specialisation. The runtime tables (function table,
  atom names, drop registrations) go in the shared unit, built from the reachable set
  (precompiled-stdlib plan §3).
- Functions inlined into callers at the TIR level live in the caller's unit; that is why an edit
  can change two to four units instead of one. Fine at this granularity.
- Default to `lld` where present (0.10 s vs 0.27 s on forgepm).
- **Verify:** sound by construction (every unit is re-emitted, the key is its text). One unit vs
  many: same output on the `test_oracle` corpus and `bench/`; link every `test/native` fixture
  split; the capability-absence test; behaviour tests for panic locations, atom names and leaks.

**Expected:** clang ~6 s → ~0.3 s; forgepm ~16 s.

### Phase 2 — dependencies typechecked once (no server needed)

- Typecheck the stdlib and each dependency package into a **closed, immutable layer**, cached on
  disk under the package's content, the compiler identity and the layers beneath it; the app is
  checked on top. The LSP does a three-layer version of this in memory (stdlib, all dependencies
  as one blob, the open file: `lsp/lib/typecheck_cache.ml:68-87`).
- **New work on `check_module_core`, not a reuse of `check_module_with_env`.** That entry point
  skips the grant and bound checks (`typecheck.ml:13562-13575` vs `:14291-14300`), so its
  diagnostics differ from a compile's. The layered path must run the same checks as a whole-program
  check.
- **Closed layers.** No unresolved type variable may escape a layer, and a layer is deep-copied or
  Marshal round-tripped per use, as the stdlib environment is today. All 44 mutable fields of
  `Typecheck.env` get an explicit rule (shared, copied or reset); the LSP's `derive` handles 8.
- **Program-level facts a package layer can't fix on its own** are recomputed on top: the impl set
  (impls register unit-wide, `typecheck.ml:13471-13478`), nominal identities and short-name
  collisions (`Typecheck_nominal.compute` runs over the whole AST), the capability-row fixpoint
  (`typecheck_caps.ml:256-270`), and capture analysis (`capture.ml:2241-2250`). Phase 2 keeps them
  whole-program and measures them; Phase 4 makes them incremental.
- Refinement and the other proof passes skip dependency bodies, as they already skip stdlib bodies.
- **Verify:** `MARCH_INCREMENTAL_VERIFY=1` runs the whole-program typecheck as well and compares
  diagnostics and the app's type results; `scripts/types-oracle.sh` in both modes; a CI job runs
  the suite layered.

**Expected:** typecheck ~6.5 s → ~2–2.5 s (the app is 27% of the checked lines, plus the
whole-program facts); forgepm ~12 s.

### Phase 3 — `march serve`, a fork server

- **Request model:** argv, cwd and the full environment travel with the request. The server starts
  with a **scrubbed environment** and applies the request's in the child before anything lazy is
  forced; an environment digest is part of the server's key, with the compiler identity and the
  toolchain pin. `main` takes argv as a parameter (`Arg.parse` reads `Sys.argv` today,
  `bin/main.ml:8184`). Channels are flushed before each fork. The parent never runs refinement, so
  it never owns a z3 child. Check once that the linked LLVM libraries start no threads at load.
- **What the parent keeps warm:** parsed stdlib, the package layers of Phase 2, the resolver's file
  cache. The parent re-reads edited files itself before forking, so the cache stays warm across
  builds; that is parse and desugar running in the parent, with their state audited
  (`desugar_env_key`, `resolver.ml:286-291`).
- **forge client:** today every compiler call is a shell string with an environment prefix
  (`cmd_build.ml:444-461`, `cmd_test.ml:113-117`); it becomes argv plus environment, with
  auto-start, one server per key, and a fallback to one-shot mode. `forge test` is a different
  program from `forge build` (other entry, `--test`, test directory on the path, selected tests
  staged under new paths, `cmd_test.ml:379-407`): its state is keyed separately. `forge watch`
  polls every 300 ms; with the server it should push on change instead.
- Costs outside the compiler that the budget must count: preprocessors run on every build
  (`cmd_build.ml:1334-1337`), `[ffi.rust]` builds, `codesign` on macOS.
- **Verify:** binaries and diagnostics byte-identical to one-shot mode on the corpus and forgepm;
  one CI job runs the full suite through the server.

**Expected:** ~1–2 s off every build (loading layers, resolving imports); forgepm ~10 s.

### Phase 4 — per-module typecheck (changes what the typechecker guarantees)

Today a module's interface is **not** a function of the module and its imports:
- Every unannotated public function is pre-bound to one shared type variable
  (`typecheck.ml:13247-13255`), and a module checked earlier can fix it through a call site. 91% of
  forgepm's public functions and 96% of depot's are unannotated (baseline-4 §15).
- Modules are checked in resolver order (search path, depth, name: `resolver.ml:952-973`), not
  dependency order, and `forge test` relies on that order. Cyclic module graphs exist and are
  tolerated (`typecheck.ml:13266-13277`, `typecheck_reorder.ml:426-431`).

Steps:
1. **Dependency-ordered checking.** Check strongly connected groups of modules in dependency
   order, generalise at the group's boundary, and close the interface (no unresolved variables).
   This is a semantic change: some programs will infer different types or fail differently.
   Classify every difference on the corpus, forgepm and its dependencies with `types-oracle`
   before it becomes the default. It also removes `forge test`'s ordering workaround.
2. **The interface hash**, span-free: generalised schemes of all public functions, inferred ones
   included; types, constructors, visibility, opacity; aliases and records; impl heads; nominal
   identities; capability rows, scopes and grant points; scoped-parameter sets; actor signatures;
   derive sites. Spans are re-attached for diagnostics. A line inserted above a function shifts
   spans, and `type_map`, `inst_witnesses`, `Json_dispatch` and `Refine_msg` are span-keyed, so
   they are keyed by declaration plus offset instead.
3. **Program-level inputs with their own keys:** the impl set, the short-name collision set, the
   entry identity (the entry module is unwrapped and unprefixed, `typecheck.ml:13495-13499`, so
   one file is a different unit as entry and as import), test mode.
4. **The whole-program passes, made incremental:** the capability-row fixpoint over the reference
   graph (a body edit can change the row of every transitive caller, so it needs reverse edges and
   cutoff when a row doesn't change), capture analysis per function, the grant checks on changed
   rows only.
5. **Into the parent:** `exit` calls in the typechecker become exceptions; the ~40 module-level
   tables in `lib/typecheck` are scoped per check.

**Verify:** as Phase 2, plus the edit-sequence test (§5).
**Expected:** typecheck ~2 s → ~0.1–0.3 s for a body edit; forgepm ~8 s.

### Phase 5 — the proof passes and the driver's whole-program steps

The first draft assumed refinement was already per-function. It isn't: `Refine_check.check_module`
takes the whole program (`bin/main.ml:4604-4609`), followed by `Division_safety`,
`Overflow_safety`, `Panic_surface_by_proof` and `Cap_infer` over everything (`:4622-4698`). The VC
cache saves solver calls, not VC generation. Also whole-program per build: `Desugar.link_program`
(`:4372`) and `Cap_static.check_program` (`:4818`).

- Per-function VC generation and proof-pass results, keyed on the function and the contracts it
  reads; a state audit of `lib/refinecheck` (about 176 module-level refs).
- `link_program` and `Cap_static` over changed modules, or their results memoised with cutoff.

**Expected:** ~1.6 s → ~0.1 s; forgepm ~6.5 s.

### Phase 6 — incremental TIR and emission (the largest phase)

The first draft's key, "a function's body plus its callees' summaries", misses caller-driven and
whole-program inputs. Corrected design:

- **Unit: a strongly connected group of the call graph**, since Borrow is an optimistic fixpoint
  with SCC-based flips (`borrow.ml:1609-1645`), and Purity and Escape retention are call-graph
  fixpoints (`purity.ml:194-212`, `escape.ml:358-369`). Across groups, callers read summaries.
- **Knowing what's unchanged without hashing everything.** Today `Pipeline.hash_module` serialises
  and hashes the whole final TIR on every build (`lib/cas/pipeline.ml:125-217`). The lowering memo
  of Phase 4 hands out per-function hashes of lowered bodies instead, and the server keeps reverse
  maps: callers, demanded specialisations, reachability.
- **Mono:** an incremental worklist. A specialisation's key is the generic's body, the type
  arguments, **and** the impl set, the record-shape map (`mono.ml:1620-1675`) and the collision
  set, which its rewriting reads. `Dispatch_registry` becomes a value, not a global.
- **Reachability:** DCE runs three times, all from roots (`contract_pipeline.ml:147-155`,
  `:237-258`, `:361`); they become one maintained reachable set.
- **Type-level tables** (`Kind`, collision set, constructor and actor-message tags) are computed
  from all types and externs. They change only on type or extern edits, which is the "type layout
  change" class of §1 and may recompute broadly.
- **Caller-demanded clones** (Perceus owned clones, `Hof_spec` clones) are derived functions with
  their own keys, emitted where demanded.
- **Cross-function optimisation** (`Inline`, `Single_use_inline`, up to five rounds at `--opt 0`):
  per §9.1.
- **Into the parent:** the 169 module-level tables of `lib/tir`, `lib/typecheck`, `lib/desugar` as
  far as TIR needs them; `exit` calls in passes become exceptions.
- **Emission:** a unit is re-emitted only when one of its functions changed.

**Verify:** per-unit IR compared with a whole-program build in the background; the edit-sequence
test; the determinism oracle.
**Expected:** TIR and emission ~8 s → ~0.2 s; forgepm body edit **< 1 s** (§6).

### Phase 7 — patch the running program (optional)

Hot reload is a third pipeline mode today: it turns off pre-mono and early DCE, `Hof_spec` and
owned clones (`contract_pipeline.ml:147`, `:237`, `:289`, `:320`), and `forge run --hot-reload`
exists only with `--processes` on topology apps (`cmd_run.ml:166`). A dev mode that sends changed
functions to a running server is real work, not a switch. Decide after Phase 6.

### Phase 8 — persistent boundaries (the precompiled-stdlib plan, S4–S7 and S8a)

The stdlib's and each dependency's finished state on disk, so a fresh server starts fast and
projects share it.

## 5. Correctness strategy

| guard | catches |
|---|---|
| verify mode (`MARCH_INCREMENTAL_VERIFY=1`): a clean whole-program build beside the incremental one, comparing diagnostics, type results and per-unit IR | a key that misses an input |
| edit-sequence differential test (CI, Slow): scripted edit sequences on forgepm and a corpus, each incremental build compared with a clean one. Edits: change a literal, rename a local, **insert a line above a function**, add a function, change a signature, add a record field, add an impl, add a same-named type, move a module, switch the entry between build and test | everything, end to end |
| a CI job running the whole suite through the server, and one in layered mode | the server or layered path diverging from one-shot |
| state audit per stage moved into the parent, written into the PR | module-level state leaking between builds |
| determinism oracle | unstable names or orders breaking cutoff |
| `types-oracle` classification for Phase 4.1 | a semantic change slipping in unreviewed |

## 6. Budget for a body-only edit after Phase 6 (estimates)

| step | estimate |
|---|---|
| forge: detect the change, run preprocessors, talk to the server | 20–50 ms |
| re-parse one file; link declarations for one module | ~15 ms |
| typecheck one module group; capability rows and captures for what changed | 80–200 ms |
| proof passes for the changed functions | 50–100 ms |
| lower one module; TIR for the changed call group, cut off at callers | ~80 ms |
| emit the changed units (1–4 of ~167); clang `-O0` on them | 50–150 ms |
| link with lld | 100–300 ms |
| **total** | **~0.4–0.9 s** |

## 7. Effort, assuming the work is done by Opus 5.5 sessions

**Calibration from this repository** (baseline-4 §15): about 10 PRs merged a day; median 3 h from
open to merge; CI about an hour per run. March #1390 went from plan to merged in about five hours
against a 2½-day estimate. The ocap project, a comparable cross-cutting effort, took 22 PRs over
about three weeks, its large phases 12–96 h each from open to merge.

So writing code is not the constraint. What doesn't compress:
- **Your review and decisions:** each PR needs a read; the phases below add up to about 60–95 PRs.
- **CI:** an hour per attempt, so two to four attempts a day per branch.
- **Soak:** soundness-critical phases should run in verify mode in CI and in daily use for some
  days before becoming the default.
- **Debugging stale-state bugs,** which show up on the second or tenth build, not the first.

A "session" below is one Opus 5.5 run that ends in a PR: typically 2–6 hours of agent time. Calendar
time assumes this is the main project, one or two sessions in flight at once, and reviews the same day.

| phase | PRs | sessions | calendar | confidence |
|---|---|---|---|---|
| 0 cheap fixes, bench corpus | 5–6 | 5–7 | 3–5 days | high |
| 1 per-module objects (emitter units, numbering, ownership, store, lld) | 8–10 | 10–14 | 1.5–2.5 weeks | medium-high: the emitter refactor must be byte-identical, and each PR waits on the IR oracle |
| 2 dependency typecheck layers | 5–7 | 7–10 | 1–2 weeks, plus ~1 week soak | medium |
| 3 `march serve` | 6–8 | 7–10 | 1–1.5 weeks | medium-high |
| 4 per-module typecheck | 12–20 | 18–30 | 4–7 weeks, plus soak | **low** until the audits in §8 exist |
| 5 proof passes and driver steps | 6–10 | 8–14 | 2–4 weeks | low-medium |
| 6 incremental TIR and emission | 15–25 | 25–40 | 5–9 weeks, plus soak | **low** |
| 7 hot patch (optional) | 4–6 | 5–8 | 1–2 weeks | medium |
| 8 persistent boundaries | 10–15 | 12–20 | 3–5 weeks | medium |

**Totals:**
- **To ~10 s per edit (Phases 0–3):** 24–31 PRs, about **5–7 weeks**.
- **To under 1 s (Phases 0–6):** about 57–86 PRs and 80–125 sessions, **4–6 months** of calendar
  time. Phases 4 and 6 are most of it, and their ranges are wide on purpose.
- Phases 5 and 6 can overlap with the end of Phase 4 once interfaces are stable; Phase 8 can run
  alongside anything after Phase 3.

For comparison, the first draft said six to nine months of human-scale work for a smaller scope.
The review added scope (the typechecker's order dependence, the proof passes, the corrected TIR
units), and agent sessions remove most of the typing time, so the calendar estimate moved less
than either change alone would suggest.

## 8. First steps

1. Land Phase 0 (task prompt exists).
2. **Three audits, one session each, before committing to Phases 4–6.** They turn the "low"
   confidence rows into real numbers:
   - **Typecheck:** time each whole-program sub-pass on forgepm (pass 1, pass 2, capability
     fixpoint, capture analysis, nominal computation, grant checks), and list every mutable field
     and module-level table with its scoping rule.
   - **Order dependence:** run the corpus, forgepm and its dependencies with modules checked in
     dependency order (a scratch switch) and classify what changes.
   - **TIR:** time each pass on forgepm and mark it per-function, per-call-group or whole-program,
     with what each reads beyond the function.
3. Phase 1's emitter units can start in parallel with the audits; nothing in them depends on the
   answers.

## 9. Open decisions

1. **Run-time speed of dev builds.** `Inline` and `Single_use_inline` run to a fixpoint across
   functions even at `--opt 0`, and their results depend on the whole program. Function-local in
   dev builds (release keeps them) is the simple path for Phase 6. Measured consequence so far: an
   inlined function's edit already lands in its callers' units, which works at module granularity.
   Recommendation: restrict cross-function inlining in dev builds, and measure the run-time cost on
   the benchmarks when Phase 6 starts.
2. **Dependency-ordered typechecking (Phase 4.1)** changes inference results for some programs.
   It needs a language decision once the audit shows how many and which.
3. **Annotations at package boundaries.** Requiring type annotations on a package's public
   functions would make dependency interfaces independent of inference order. With 96% of depot's
   public functions unannotated, that is a migration, so it is an option, not an assumption.
4. **One resident process for builds and the LSP, or two.** Start with two; converge after
   Phase 4, when they hold the same state.

## 10. Measurements behind §2 (2026-12-02)

On forgepm (renamed packages, compiler `69902fb8`, since current `main` rejects forgepm under ocap
phase 8c-2), baseline-4 machine, two runs each:
- With and without `--no-opt`: TIR plus emission 7.8/6.5 s with the optimiser, 7.2/6.4 s without;
  clang the same. The optimiser's own window shrinks (2.6 s → 0.8 s), but earlier passes and
  emission grow by about as much.
- `clang -c -O0` of the whole program: 5.8 s, a 14 MB object. Linking it with the compiler's own
  link line: 0.26–0.28 s with the default `ld`, 0.10–0.37 s with `lld` (0.10 s warm).
- Unit stability, annotation counts, process-global counts and repository throughput: baseline-4
  §15.

## 11. Review record

### First draft, reviewed 2026-12-02 against the source (independent read)

Five blockers, four should-fixes, one note; all folded in above.
1. **A module's interface is not determined by the module and its imports.** Unannotated public
   functions share a type variable that an earlier-checked caller can fix; check order is not
   dependency order; cyclic module graphs exist; layers share mutable type-variable cells.
   → Phase 4 step 1, closed layers in Phase 2, §9.2–9.3.
2. **The check reads program-global facts no import-keyed hash covers:** the impl set, nominal
   identities, the capability-row fixpoint, capture analysis, the entry's unwrapping.
   → Phase 4 steps 2–4; kept whole-program and measured in Phase 2.
3. **The LSP precedent was overstated.** `derive` resets 8 of about 91 fields; the LSP has three
   layers, none per module; `check_module_with_env` skips the grant checks; `root_cap_allowed` no
   longer exists. → Phase 2 is new work on `check_module_core`.
4. **"Body plus callee summaries" misses caller-driven and whole-program inputs** in Mono, DCE,
   Kind, Borrow, the clone passes and Opt, and the plan had no way to know a function is unchanged
   without hashing the program. → Phase 6's corrected design.
5. **Refinement and the driver's whole-program steps had no phase,** and the ~50 ms budget line
   assumed per-function work that doesn't exist. → Phase 5, and §6.

Should-fixes: the server's request model (environment, argv, z3, flush), → Phase 3; `exit` calls
must become exceptions before a stage moves into the parent, → Phases 4 and 6; ownership of
cross-module code in per-module units, → Phase 1; forge's shell-string calls, `forge test` as a
different program, and per-build forge costs, → Phase 3. Note: span shifts and span-keyed tables,
→ Phase 4 step 2.

Also changed by measurement the same day: per-module units are stable under body edits only with
per-unit numbering (158 of 167 units change without it, 4 with it); the coarse on-disk caches moved
ahead of the server; the fork model is kept for good instead of being a first step.

**Verified correct by the review:** about 40 module-level tables in `lower_state.ml`; lowering's
fresh names are per function; the resolver's file cache is content-keyed; Defun lambdas belong to
their host; `Dispatch_registry` is a global reset per Mono run; the binary key is the whole-program
TIR hash; the Opt loop runs whenever `opt` is on; forge compiles tests with `--compile --test --opt 0`.

**Not yet verified:** stage timings and pass shares inside typecheck and TIR (§8's audits);
Escape, Drop and Perceus internals; hot reload and `--compile-so`; whether FFI C objects are
cached; `Tir_verify` and `march query` under the server; whether the linked LLVM libraries start
threads at load.
