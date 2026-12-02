# Incremental compiler — plan

**Date:** 2026-12-02
**Status:** proposed. Phase 0 is under way (March #1390 merged; the check cache and folding the
check into the compile have a task prompt). A resident compiler is accepted (maintainer,
2026-12-02). One open decision: run-time speed of dev builds (§8).
**Umbrella for:** `specs/plans/precompiled-stdlib-plan.md` (now Phase 6, plus shared groundwork)
and the parent plan's B6 / memo layer (`specs/plans/incremental-codegen-cas-plan.md` §12, §17).
Numbers: `specs/plans/incremental-codegen-cas-baseline-4.md` §12–§14 and §10 below.

## 1. Target

**A body-only edit to one function in a forgepm-sized app compiles in under 1 s**, measured from
saving the file to a linked binary (or to the first test running), with a warm resident compiler,
at `--opt 0`.

| edit | target (warm) |
|---|---|
| body-only change inside one function | **< 1 s** |
| signature change (dependents re-checked) | < 3 s |
| type layout change (a field added to a widely used record) | < 5 s |
| first build after starting the resident compiler | no worse than today's cold build |
| `--opt 2` release build | unchanged: whole-program, as today |

"forgepm-sized": ~80 000 lines across the app and its dependencies, plus the stdlib.

## 2. Why this needs a different architecture

forgepm after Phase 0's fixes, per one-line edit (baseline-4 §14; §10 below):

| stage | time | works over |
|---|---|---|
| load stdlib env, resolve imports | ~1 s | everything |
| typecheck (stdlib from cache) | ~6.5 s | the app and every dependency |
| refinement check | ~1.6 s | ~0.7 s of it a fixed cost, even for a 6-line program |
| TIR passes | ~6 s | all ~3 000 functions |
| LLVM emission | ~2 s | 25 MB of IR |
| clang `-O0` | ~6 s | the whole program |
| link | 0.1–0.3 s | the whole binary (lld 0.10 s warm, ld 0.27 s) |

Every stage but the link scales with the **program**, not the **edit**. Making each pass 2–3×
faster is worth doing, but sub-second needs ~25×. Two measured dead ends: turning off the TIR
optimiser (`--no-opt`) saves nothing in total, because the unoptimised code makes the other passes
and emission slower; and the linker is already cheap.

So every stage has to do work proportional to the edit, and no stage may even **load**
whole-program state per build: reading the cached stdlib typecheck environment alone takes 0.4 s.
That means two commitments:

1. **A resident compiler** keeps the program's state in memory between builds.
2. **Incremental work at file, module and function granularity with early cutoff**: recompute
   the edited piece, and if its outward-facing result (interface, summary, IR) didn't change,
   stop there.

## 3. Architecture

```
forge build / test / run / watch ──► march serve (one per project root and compiler identity)
                                       │  file cache        (per file, by content)          ← #1390
                                       │  module typecheck  (per module, by source + imported interfaces)
                                       │  module lowering   (per module)
                                       │  function TIR      (per function, by body + callee summaries)
                                       │  unit objects      (per unit, by IR text)          ← precompiled-stdlib S2/S3
                                       └► link (lld) ─► binary
                                          optional: patch a running process instead (hot reload)
```

- **`march serve`**: a per-project resident process, listening on a Unix socket under `.march/`.
  `forge` uses it when present and starts it on demand; every command still works without it
  (one-shot mode, today's path). It exits when idle, and restarts when the compiler binary or the
  stdlib changes (the key is `Cas.compiler_identity`). A request carries argv, cwd and the
  relevant environment (`MARCH_LIB_PATH`, flags); the response streams stdout, stderr and the
  exit code, so forge's diagnostics handling is unchanged.
- **A memo layer** (the parent plan's §12): `Memo.query name key f` with recorded dependencies
  and early cutoff on the result's hash. In memory first; an on-disk tier later (Phase 6) for fast
  restarts and sharing across projects.
- **One pipeline, two modes.** The release build is the same pipeline with the incremental caches
  off and whole-program optimisation on. CI runs both, so they can't drift apart.

### 3.1 The state problem, and why Phase 1 is a fork server

The compiler assumes one compile per process: lowering keeps about 40 module-level tables
(`lib/tir/lower_state.ml`), and there are pass counters, `Provenance`, `Clo_flags`,
`Dispatch_registry`, `Hot_reload` tables, desugar counters and more. A resident compiler that runs
builds in-process must reset all of it between builds, and a missed one is a stale-state bug that
appears only on the second build.

So Phase 1 is a **fork server**: the parent loads the warm, read-only caches (parsed stdlib,
stdlib typecheck environment, the resolver's file cache), then forks a child per request; the child
runs today's one-shot pipeline on a copy-on-write image of that state. No state can leak between
builds. Results the parent should keep (new file-cache entries, typecheck results, objects) come
back through the on-disk CAS at first, and later as explicit values.

Each later phase moves one stage's state into an explicit cache in the parent: module typecheck
results in Phase 3, function TIR in Phase 4. Each such move needs an audit of that stage's
module-level state. The LSP already did this for the typecheck environment: `typecheck_cache.ml`
lists every mutable field of `Typecheck.env` and copies it per analysis. That is the precedent.

## 4. Phases

Each phase ships on its own, gets faster builds to users, and has its own verify mode.

### Phase 0 — cheap fixes (in progress)

- March #1390: `march check` stops re-parsing the library path per file. Done (baseline-4 §14).
- forge's check cache for warning-only results, and folding the check into the compile: task
  prompt written; todos `specs/todos/2026-12-02-forge-check-cache-needs-zero-warnings.md`,
  `specs/todos/2026-12-02-forge-build-typechecks-twice.md`.
- The fixed ~0.7 s refinement cost (`specs/todos/2026-12-02-refinement-fixed-cost-per-compile.md`)
  and the other S1 items of the precompiled-stdlib plan.

**Expected:** forgepm one-line edit ~38 s → ~22 s.

### Phase 1 — `march serve` as a fork server (2–3 weeks)

- The socket protocol, the forge client with auto-start and one-shot fallback, idle exit, restart
  on compiler-identity change, a lock so two forge processes share one server.
- Warm state loaded before forking: parsed stdlib, stdlib typecheck environment, the resolver file
  cache. The child is today's pipeline.
- `forge watch` uses it.
- **Verify:** binaries and diagnostics byte-identical to one-shot mode over the test corpus and
  forgepm; `scripts/ir-oracle.sh` through the server.

**Expected:** ~1–2 s off every build (load and resolve). Small alone; everything later lives here.

### Phase 2 — per-module objects (3–4 weeks)

- The precompiled-stdlib plan's S2 (emitter units, **no program-wide counter in any unit's text**)
  and S3 (objects keyed on each unit's IR text), with units at **module granularity** for user and
  dependency code, not only a stdlib/user split. Units are re-emitted every build, so this is sound
  by construction: a key on the exact IR text cannot serve a stale object.
- Default to `lld` where available (0.10 s vs 0.27 s on forgepm).
- **Verify:** one unit vs many, same program output; the guards in the precompiled-stdlib plan's S3.

**Expected:** clang ~6 s → well under 1 s on a one-module edit; forgepm ~14–16 s. TIR and emission
still run over everything.

### Phase 3 — per-module incremental typecheck (6–10 weeks; the largest front-end change)

- **Unit:** a source module. **Key:** its source digest plus the **interface hashes** of the
  modules it imports. **Interface:** exported types, signatures, impls, capability rows, and
  whatever else a dependent's typecheck reads. A body-only edit leaves the interface unchanged,
  so dependents keep their results.
- **Mechanics:** module-by-module layering of the typecheck environment, in the order
  `Typecheck_reorder` already computes. Each layer gets its own copy of the mutable fields, as the
  LSP's `derive` does. `type_map` and `errors` are segmented per module, because today every layer
  writes into one shared table (the parent plan's §12 names this as the real hazard).
  `check_module_with_env_full` is the starting point; today it is REPL-only (`root_cap_allowed`).
- **Lowering per module too:** the Pass-1 tables in `lower_state.ml` become a value that can be
  saved and restored (precompiled-stdlib plan S4.5).
- **Refinement:** per-function, through the existing VC cache; the fixed cost is fixed in Phase 0.
- **Verify:** `MARCH_INCREMENTAL_VERIFY=1` re-runs the whole-program typecheck in the background
  and compares diagnostics and the per-module type results; `scripts/types-oracle.sh` through the
  server; an edit-sequence test (§5).

**Expected:** typecheck ~6.5 s → ~0.1–0.3 s for a body edit; forgepm ~8 s.

### Phase 4 — per-function incremental TIR and emission (8–12 weeks; the hardest phase)

- **Unit:** a function, after monomorphisation. **Key:** its own body plus the **summaries** of
  its callees: the summary record designed in the precompiled-stdlib plan (S4.3: signature, borrow
  modes, `may_retain`, purity, allocation facts, capability use, native-vector ABI, TCO group,
  owning-closure verdicts, inline body).
- **Pass by pass:**
  - Mono: memoised per specialisation, keyed on the generic's body hash plus the type arguments.
  - Defun: lambdas belong to their host function.
  - Borrow and Escape: already decided by callees, so they read summaries.
  - Perceus and Drop: per function; drop glue memoised per type.
  - The per-function `Opt` passes stay; cross-function decisions follow §8's decision.
- **Emission:** a unit is re-emitted only when one of its functions changed, using Phase 2's
  per-unit machinery.
- **Verify:** as Phase 3, plus per-unit IR compared against a whole-program build in the background.

**Expected:** TIR and emit ~8 s → ~0.1–0.3 s; forgepm body edit **< 1 s** (budget in §6).

### Phase 5 — patch the running program (optional, 2–3 weeks)

Hot code reload already exists: slots, `--compile-so` patches, signed activation. In a dev mode,
`march serve` sends the changed functions to a running `forge run` server instead of relinking and
restarting. That suits server apps, where restarting loses state. Test runs relaunch cheaply and
don't need it.

### Phase 6 — persistent boundaries (the precompiled-stdlib plan)

Write the stdlib's, and then each dependency's, finished state (interface, summaries, objects) to
disk, so a fresh `march serve` starts fast and projects share it. This is the precompiled-stdlib
plan's S4–S7 and S8a, with one change of role: those plans are now the persistence layer of the
incremental compiler, not its first deliverable. Its boundary rules (§3 there) are exactly what
Phases 3 and 4 need at module boundaries.

## 5. Correctness strategy

A stale typecheck result or TIR summary is a silent miscompile, so each phase lands with:

| guard | catches |
|---|---|
| **verify mode** (`MARCH_INCREMENTAL_VERIFY=1`): after an incremental build, a background clean build compares diagnostics, per-module types and per-unit IR | a key that misses an input |
| **edit-sequence differential test** (CI, Slow): replay scripted edit sequences on forgepm and a corpus (change a literal, rename a local, add a function, change a signature, add a record field, add an impl, move a module, add a dependency) and compare each incremental build with a clean one | everything above, end to end |
| **CI job through the server** for the full suite | the server path diverging from one-shot |
| **determinism oracle** | unstable names or orders breaking cutoff |
| **state audit per phase** | module-level state that leaks between builds once a stage runs in the parent |

## 6. Budget for a body-only edit after Phase 4 (estimates)

| step | estimate |
|---|---|
| detect the change, re-parse one file | ~10 ms |
| typecheck one module (interface unchanged) | 50–150 ms |
| refinement for the changed functions (VC cache) | ~50 ms |
| lower one module | ~20 ms |
| TIR for the changed functions, cut off at callers | ~50 ms |
| emit one unit | ~20 ms |
| clang `-O0` on one unit | 30–100 ms |
| link with lld | 100–300 ms |
| **total** | **~0.35–0.7 s** |

The link is the largest fixed cost; Phase 5 avoids it for server apps.

## 7. Effort

| phase | estimate |
|---|---|
| 0 | weeks, under way |
| 1 | 2–3 weeks |
| 2 | 3–4 weeks |
| 3 | 6–10 weeks |
| 4 | 8–12 weeks |
| 5 | 2–3 weeks, optional |
| 6 | per the precompiled-stdlib plan |

About six to nine months to the sub-second target. Users feel each phase: ~22 s after Phase 0,
~14–16 s after Phase 2, ~8 s after Phase 3, under 1 s after Phase 4.

## 8. Open decisions

1. **Run-time speed of dev builds.** Some optimisations depend on the whole program by design:
   inline a function only if it has exactly one caller anywhere (`Single_use_inline`), HOF clone
   budgets, owning-closure verdicts. Making them function-local in dev builds (release builds keep
   them) is the simple path for Phase 4; dev binaries would run somewhat slower. The alternative
   tracks those decisions as dependencies, which costs cutoff and complexity. **Recommendation:**
   function-local in dev builds; measure the run-time cost on the benchmarks when Phase 4 starts.
2. **One resident process for build and LSP, or two.** Sharing one gives the editor and the build
   the same state. Start separate (`march serve` reuses the LSP's layering code), converge after
   Phase 3.
3. **Where the server's state lives on disk** between restarts before Phase 6: nothing (rebuild
   warm state on start), or the CAS. Start with nothing.

## 9. First steps

1. Land Phase 0 (task prompt exists).
2. Add a forgepm corpus to `scripts/compile-time-bench.sh` with the edit kinds of §1, and a mode
   that measures through `march serve` once it exists. Dependencies come from git tags, since the
   registry client can't be reached through a proxy (baseline-4 §12).
3. Design note for Phase 1: socket protocol, auto-start and locking, what's loaded before fork,
   how results flow back to the parent.
4. Start the Phase 3 state audit early, in parallel: list every module-level mutable value the
   typechecker and lowering read or write, with how it would be scoped per module. It decides
   Phase 3's real size, and the 6–10 week estimate is uncertain until it exists.

## 10. Measurements behind §2 (2026-12-02)

On forgepm (renamed packages, old compiler `69902fb8`, since current `main` rejects forgepm under
ocap phase 8c-2), baseline-4 machine, two runs each:
- With and without `--no-opt`: TIR plus emission 7.8/6.5 s with the optimiser, 7.2/6.4 s without;
  clang the same. The optimiser's own window shrinks (2.6 s → 0.8 s), but earlier passes and
  emission grow by about as much.
- `clang -c -O0` of the whole program: 5.8 s, a 14 MB object. Linking it with the compiler's own
  link line: 0.26–0.28 s with the default `ld`, 0.10–0.37 s with `lld` (0.10 s warm).
