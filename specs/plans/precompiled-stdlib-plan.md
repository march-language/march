# Precompiled stdlib — implementation plan

**Date:** 2026-12-02. Second draft, after an independent source-checked review found six blockers
in the first (§10).
**Status:** measured (`specs/plans/incremental-codegen-cas-baseline-4.md`, including forgepm in
§12). Nothing built. Go criterion 2 is answered (§1.1): S1a, S1–S3 can start, S1a first. S4 onward
follows the checkpoint after S3 (§8.2).
**Now part of:** `specs/plans/incremental-compiler-plan.md` (2026-12-02), whose target is a
sub-second body-only edit with a resident compiler. In that plan, this plan's S1a/S1 are Phase 0,
S2/S3 are Phase 2 (at module granularity), S4's summary record and lowering-state work are shared
groundwork for Phases 3–4, and S4–S7 plus S8a are Phase 6, the persistence layer.
**Parent:** `specs/plans/incremental-codegen-cas-plan.md`, Part B. This plan replaces its B2–B5
path. Where the two disagree, this file is newer. Line anchors are from 2026-12-02.

## 1. The problem

Every compile re-does all the stdlib work the program reaches. For `examples/topology_app`
(156 lines of March, 54 of 141 stdlib modules reached, 23 MB of LLVM IR) a one-line edit at
`--opt 0` takes 12–15 s on the baseline-4 machine. The machine's speed drifts ~30% between
runs, so this plan quotes **shares**:

| stage | share of the edit |
|---|---|
| front end (typecheck, refinement) | ~10% |
| whole-program TIR (lower … opt, hashing) | ~32% |
| LLVM emission | ~16% |
| `clang -c` (linking is negligible) | ~36% |

Of the emitted IR, **93% is program-independent in principle**: monomorphic stdlib functions
(50%) plus the specialisations and glue the stdlib itself demands (43%). Only ~7% is user code
and stdlib code that exists because of user code (baseline-4 §10). User code is ~8% of the front
end and TIR work (§9). `forge build` and `forge test` compile at `--opt 0`, where the TIR
optimiser still runs, so the dev loop pays all of this.

### 1.1 Goal (go criterion 2, answered 2026-12-02)

The maintainer's answer: **local recompiles and `forge test` start-up must be fast for larger
programs.** "No one wants to wait 15 seconds to start running a few tests."

So the two loops this plan serves are:
- **Edit, `forge build` / compiled run, at `--opt 0`.**
- **Edit, `forge test`.** It compiles `lib/` plus every test file into **one** test-runner binary
  with `march --compile --test --opt 0` (`forge/lib/cmd_test.ml:99-115`, `:373-411`), then runs it.
  The wait before the first test is the whole compile.

Measured for the test loop (baseline-4 §11): `test/stdlib/test_dataframe.march` (1 263 lines,
85 tests) takes **~6–7 s** to compile after editing one test, and **~0 s** to run all 85 tests.
The split is the same as topology's: front end ~29%, TIR ~28%, emit ~11%, clang ~31%.

**Targets**, after a one-line edit on the baseline-4 machine at `--opt 0`: topology-sized programs
and test binaries start in **under 3 s**, with nothing regressing for small programs. These are
targets, not estimates; §6 says how far each step is expected to get.

**A real application, forgepm** (baseline-4 §12: 22 000 lines, four dependencies totalling
~61 000 more). After a one-line edit, `forge build` takes **~150 s**, and the stdlib is not the
main problem:
- **~120 s is `march check`, run by `forge build` before compiling.** 104 s of it is import
  resolution re-parsing the whole library path once per file, and it runs even when nothing
  changed, because forge's check cache isn't written for a project with warnings.
- **The compile is 26–27 s:** ~9–11 s typecheck, ~6 s TIR, ~2 s emit, ~7 s clang. Of the
  typecheck, 2–4.5 s is the stdlib checked from scratch, because library modules named `Crypto`,
  `Html` and others replace stdlib modules and turn off its cache; the other ~6.5 s is forgepm and
  its dependencies (baseline-4 §13).
- **The emitted code is a third each:** forgepm ~34%, its dependencies ~31%, the stdlib ~30%.

So for larger programs the order of work changes: forge's own overheads first (S1a, days of work
for ~80% of the wait), then the stdlib, then dependencies (S8a), which for forgepm matter as much
as the stdlib.

Two consequences for the plan:
- **Test mode is first-class, not a fallback.** `--test` changes code (`Mock_dispatch` rewrites
  interceptable operations), so it needs its own artifact from the first staged build (S6), and
  the benchmark harness needs a test-mode corpus (S1).
- **For larger programs, user code eventually dominates.** Once the stdlib is staged, editing a
  test still recompiles all of `lib/`. The same staging applies one level down: dependencies, then
  the project's `lib/`, then its tests (S8).

## 2. Target: staged compilation

Compile in two stages, and never let stage A see the program:

```
Stage A  stdlib alone  ─► core artifact   (once per compiler, stdlib sources, target, flag set)
Stage B  user program against the artifact ─► program unit + shared unit
link     libmarch_std.a + program unit + shared unit + runtime
```

**The correctness argument is the staging itself.** If the pipeline that compiles the stdlib
never reads the user program, no decision about stdlib code can depend on it. There is no list of
whole-program inputs to keep complete (the first draft had such a list in its S3, and review
showed it was incomplete, §10 finding 5). What needs care is the **boundary**: how stage B treats
functions and types it did not compile (§3).

The core is the **whole stdlib**, a fixed universe, not "the stdlib this program reaches".
Decisions like single-use inlining, clone budgets and owning verdicts differ between a pruned and
a full stdlib, so a per-program subset cannot be the reference (§10 finding 5, last bullet).

**Artifact contents:**

| Part | What | Used for |
|---|---|---|
| `libmarch_std.a` | Every monomorphic stdlib function, plus every specialisation, clone and glue function the stdlib demands of itself; `-ffunction-sections` | linking |
| symbol table | Every symbol the archive defines, with its derivation (`List.map$…`, `__drop$<ty>`, `f$own<i>`, `$hspec$`, `$ufast$`, `$mapfast$`) | Stage B looks here **before** deriving a function, and declares it if present. Without this, both sides emit the same deterministic name as two strong definitions, possibly with different bodies (finding 2) |
| summaries | Per function: signature and `fn_kind`; borrow modes; `may_retain`; purity; allocating/retaining (with reason chain); panicky; IO; Portable positions; static-closure params and `oc_useful`; owning-apply verdict and `clo_boxes`; native-vec indices; TCO group; transitive capability use; impl and sig hashes; provenance span | every stage-B pass or analysis that reads a callee's facts |
| bodies | Three stages, because different consumers clone from different points (finding 4): **post-lower** generic bodies (Mono); **pre-Borrow** bodies of clone-eligible functions (Hof_spec, Perceus owned clones, which build from the pre-RC body, `perceus.ml:1244-1247`); **final** bodies of inlinable functions (`Inline`, `redirect_unboxed`) | specialising and inlining across the boundary |
| interface | Typecheck env (today's `get_stdlib_tc_env` cache); lowering's Pass-1 state (interface table, impl symbols, ctor and type tables, actor mailboxes, aliases, `stdlib_impl_syms`, `fn_needs_tbl`: about 40 process-global tables in `lower_state.ml`); `Provenance`, `Handler_owner`, `Dispatch_registry`, `Migrate_msg_pins`; kinds, constructor tags, actor message tags, atom names | typechecking and lowering the user module without re-lowering the stdlib |

**Precedent, and its limit.** The REPL/JIT compiles the whole stdlib alone into a cached `.so`
(`repl_jit.ml:2033-2135`) through the real Mono/Perceus/Drop passes, freezes the collision set
for it, and keeps a set of already-compiled functions. That proves stage A is feasible: the
stdlib typechecks, lowers and monomorphises without a `main`. It is **not** a precedent for stage
B: every JIT fragment re-lowers the stdlib from AST and re-runs the passes over its bodies,
discarding duplicates only at emission, and it skips Fusion, Hof_spec, Opt and unboxing (finding
8). Nothing in the compiler today runs a pass against a March callee that has no body.

## 3. The boundary: what stage B must get right

| Item | Today | Rule under staging | Kind of work |
|---|---|---|---|
| **Collision status** | Keyed by **short name** (`collision_set.ml:77-78`), so a stdlib type and a user type with one short name collide together or not at all; dispatch needs both Boxed and globally tagged (`llvm_dispatch.ml:14-18`); stdlib bodies and entry-file types use bare names, so `TCon "Chart"`, `f$Chart`, `__drop$Chart` can name either type | Collision status, tags, kind and impl-name qualification become per **full name**; every stdlib type name is reserved the way `Option`/`Result`/`List` are today (`lower_types.ml:60-75`), so a user type that shares one is renamed and the stdlib type is untouched | **Language and compiler redesign** (finding 3). Own design note first |
| Constructor tags, actor message tags | Collision tags from a counter over all types; actor tags by hash plus linear probing over all keys in sorted order (`llvm_toplevel.ml:1031-1068`), so a user key can move a stdlib actor's tag | Stdlib keys numbered first, in the artifact; user keys after | mechanical |
| Interface resolution inside stdlib bodies | Depends on the program's impl set: `$single_impl$` (`mono.ml:1130-1136`), `return_position_single_impl` (`:922-930`), collision dispatch (`:813-866`), the `show` → `to_string` fallback (`:1160-1163`) | Resolved in stage A against the stdlib's impls only. A stdlib **generic** specialised in stage B resolves against stdlib impls plus the program's | needs a count of how many monomorphic stdlib bodies hit these, then a rule |
| Authority frames | One whole-program `has_frames` flag rewrites every authority-reaching lambda, stdlib included (`bin/main.ml:5160-5172`, `auth_rt.ml:1158`) | Stage A fixes the flag for the stdlib (measure first: does the stdlib alone set it?); stage B's flag covers program code | design, small |
| Other pre-Mono whole-module rewrites | `Net_scope.rewrite`, `Auth_rt.grants`, `Mock_dispatch` (`bin/main.ml:5108-5168`) | Check each for effects on stdlib bodies; test-mode gets its own artifact | audit |
| Kinds of stdlib types | A user extern mentioning a stdlib type forces it Boxed (`kind.ml:121-127`) | Fixed in the artifact; a user extern that needs a Boxed form gets a shim, or is rejected (§8.4) | design, small |
| Derived functions | Mono, Drop, Perceus, Hof_spec, Native_map_inline mint names deterministically | Consult the artifact's symbol table first; emit only what it lacks | mechanical, per pass |
| Clones of core functions in program code | Hof_spec and owned clones copy bodies that allocate the core's closure types | A clone or inline whose site would contradict the core's owning verdict (fails `closure_escapes`, or is an `EStackAlloc`) is **refused**; otherwise it is a double release (`drop.ml:975-990`) | enforcement in the pass, not a leak test |
| Analyses over "all functions" | `Purity` treats an unknown callee as pure (`purity.ml:162-170`); `Alloc_contract`, `Policy_dce`, `Portable` run fixpoints over `tm_fns` only; only `Escape` is conservative | Each reads the summary for a core callee. Their **diagnostics** must match the whole-program path, not only the code | mechanical, per analysis; verify mode compares diagnostics |
| Runtime tables | `@march_fn_table` holds a pointer to **every** function (3 109 in topology); drop-pair and record-drop tables take more addresses | Tables are built in the **shared unit from the reachable set**, or from linker-collected per-function sections. A core unit that carried its own tables would pin the whole stdlib, and `--gc-sections` would strip nothing | design (finding 1) |
| Capability-by-absence | The linker drops runtime functions the program never references (`bin/main.ml:6940-6954`); `forge cap inspect` reads what remains | Must still hold: a test that a hello-world binary has no net or file runtime symbols, in CI from the first staged build | guard |
| Capability markers | From the whole emission's `called_syms` | The program emits markers for the core functions it reaches, from the summaries' transitive capability use | mechanical |
| Binary cache key, remote hashes | `Pipeline.hash_module tir` keys the binary on whole-program TIR; RPC and `remote_ref_hashes` constants bake Merkle hashes over callee graphs (`llvm_toplevel.ml:1704-1760`) | The artifact key folds into the binary key; the artifact supplies per-function hashes that the whole-program path reproduces, or staged and fallback builds of one source disagree on the wire | design |
| Optimisation across the boundary | Whole-program: `Single_use_inline`, Hof_spec budgets, known-call, inlining all see everything | Inside the stdlib: stdlib-only. Program → core: only through stored bodies, under each pass's usual rules | benchmark gate (§5) |

## 4. Steps

```
S1a forge overheads, S1 cheap wins ─────────────────────────┐ (independent, start here)
S2 emitter units ──► S3 IR-keyed object cache ──► GATE ──► S4 boundary groundwork ──► S5 staged pipeline, in process
                                                                                  ──► S6 artifact on disk ──► S7 default on, shipped
                                                                                                              S8 --opt 2, targets, per-module
```

### S1a — forge's own overheads (days; the largest win for larger programs)

Found on forgepm (baseline-4 §12), where they are ~80% of the edit-to-build wait:
- ~~**`march check` re-parses the library path once per file**~~: done, March #1390. On forgepm
  the check went from ~95–104 s to ~16–18 s and `forge build` after an edit from ~120 s to
  ~38 s (baseline-4 §14).
- **forge's check cache needs zero warnings,** so a no-change `forge build` of a project with
  warnings re-runs the whole check. `specs/todos/2026-12-02-forge-check-cache-needs-zero-warnings.md`.
- **Shadowing a stdlib module name turns off the stdlib typecheck cache** in both check and
  compile; forge task modules (`Forge`) and Bastion trigger it.
  `specs/todos/2026-12-02-stdlib-shadowing-disables-typecheck-cache.md`.
- **`forge build` typechecks everything twice** (check, then compile).
  `specs/todos/2026-12-02-forge-build-typechecks-twice.md`. Decide after the first item lands.
- A **forgepm corpus** for `scripts/compile-time-bench.sh`: needs the dependencies vendored or
  fetched by git tag, since the registry client can't be reached through a proxy.

Measured after the first item and the package renames (baseline-4 §14): `forge build` after a
one-line edit ~38 s (check ~16 s + compile ~22 s), down from ~120 s; nothing changed ~18 s. The
check cache and folding the check into the compile are what's left of S1a: about 22 s per edit,
and close to nothing for a no-change build.

### S1 — Cheap wins for every compile (days)

These help small programs most, which staging helps least.
- Atom-table scan, 0.2 s per compile: `specs/todos/2026-12-02-atom-table-reference-scan.md`.
- Stdlib env cache key (marshals and MD5s the whole stdlib AST per compile):
  `specs/todos/2026-12-02-stdlib-env-cache-key-hashes-whole-ast.md`.
- Fixed ~0.7 s refinement cost: `specs/todos/2026-12-02-refinement-fixed-cost-per-compile.md`.
- **A test-mode corpus in `scripts/compile-time-bench.sh`**: `test/stdlib/test_dataframe.march`
  under `--compile --test`, with an edit recipe that renames a test and one that adds a test. Every
  later step reports both loops.

### S2 — Emitter units (2–3 weeks, 4 PRs; byte-identical with one unit)

Needed by everything after it. `Llvm_toplevel.emit_module` (`llvm_toplevel.ml:1636-2559`)
becomes `prepass` / `emit_unit` / `emit_shared`:
- `unit_ir` carries what the finaliser reads today from global accumulators and text scans.
- Every unit's ctx comes from the **whole** prepass; cross-unit `declare`s use the real `k_table`,
  not `fn_declare_str`'s `Kind.empty` (`llvm_toplevel.ml:655-671`).
- **No program-wide counter reaches a unit's text:** emitter SSA names, block labels, `@.str<N>`,
  TIR temporaries (`_i<N>`, `$df<N>`, `$jp<N>`) become per-function or per-unit (baseline-4 §5).
- Runtime registries with one slot become lists (`march_fn_table_register`,
  `march_rc_sites_register`); the native atom namer gets the JIT's registry fallback; drop
  registrations go one per unit.
- **Tables from the reachable set** (§3): design this here, since S3 already links two objects.
- On-demand helpers (`$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*`) are `linkonce_odr` with
  more than one unit.
- **Guard:** `scripts/ir-oracle.sh` zero diff with one unit (prove it red first); full suite.

### S3 — IR-keyed object cache in today's pipeline (1–1½ weeks)

The first step users feel, with no semantic change. Emit two units (stdlib-derived, user), cache
each object under `BLAKE3(unit .ll text ++ compiler identity ++ cc identity ++ flags)` in
`~/.march/cas/objects-v1/`. A key on the exact IR text cannot serve a stale object; the partition
affects hit rate only. With S2's counters fixed, the stdlib unit hits on leaf, new-string,
new-function and new-atom edits (baseline-4 §5). It misses when user code changes a
whole-program decision or adds a specialisation, which costs time, never correctness.

- Expected: **about a third off the edit** when the stdlib unit hits (its clang time). The
  prototype measured 0.27 s against 4.28 s of `clang -c` at `-O0`.
- Guards: one unit vs two, same output and exit code on the `test_oracle` corpus and `bench/`;
  link every `bench/*.march` and `test/native` fixture split; behaviour tests for panic location,
  atom names across units and leak deltas; the hello-world capability-absence test.
- Partition from provenance, after Drop and actor lowering record it for their glue
  (baseline-4 §2 gaps).
- Test binaries: test names, the test table and the failure-message strings that embed the file
  name go in the shared unit. On `test_dataframe`, renaming a test changed only those strings in
  the stdlib part, and adding a test changed 894 stdlib functions by renumbering only
  (baseline-4 §11). The stdlib part is 1.6 s of the 1.8 s `clang -c`.

### CHECKPOINT (§8.2)

Re-measure both loops. S1–S3 should take roughly 25–40% off an edit for about six weeks of work,
which does not reach §1.1's target, so the question here is not whether to continue but whether
the S3 numbers match the prototype's before the expensive part starts.

### S4 — Boundary groundwork (4–6 weeks; each item lands in today's compiler and stands alone)

1. **Per-full-name collision status** with reserved stdlib type names. Design note, then
   `Collision_set`, Kind, tag assignment, Mono dispatch, impl-name qualification,
   `Lower_types.shadowing_tir_name`. Guards: `scripts/types-oracle.sh`, the collision tests,
   `test/errors`; `specs/lang/` and `CHANGELOG.md` updated.
2. **Stdlib-first numbering** for constructor tags, actor message tags, `record_to_typename`.
3. **A summary record** (`lib/tir/summary.ml`) with the fields in §2, computed in today's
   pipeline and checked against the facts each pass computes itself. No consumer yet: this proves
   the list is complete pass by pass. Each of `Purity`, `Alloc_contract`, `Policy_dce`,
   `Portable`, `Escape`, `Borrow`, `Perceus`, `Drop`, `Hof_spec`, `Inline`, `Native_map_inline`,
   `Cap_static` gets a "callee facts" accessor that reads either a body or a summary.
4. **Counts to settle open rules:** how many monomorphic stdlib bodies hit the program-dependent
   interface-resolution paths; whether the stdlib alone sets `has_frames`; what `Net_scope` and
   `Auth_rt.grants` do to stdlib bodies.
5. **Lowering state as a value:** the Pass-1 tables in `lower_state.ml` behind one record that can
   be saved and restored (the parent plan's §12 wanted this for other reasons).

### S5 — Staged pipeline, in process (4–6 weeks)

`MARCH_STAGED=inprocess`: one process runs stage A over the whole stdlib, then stage B over the
program, with no disk artifact. Slow (it compiles the whole stdlib every time: about 46 MB of IR
in the JIT's prelude), so it is a **test mode**, and it is the **reference semantics** for S6.

Guards, all in CI before S6 starts:
- The whole test suite and the `test_oracle` corpus under `MARCH_STAGED=inprocess`: same program
  output, same diagnostics as today's pipeline. Byte-identical IR is **not** expected here:
  inlining copies a callee body as of the current optimiser iteration, and the staged pipeline
  supplies final bodies.
- Benchmarks at `--opt 2`: within 3% of today, per benchmark (`bench/float_closure_calls` and
  `list_ops` for the clone boundary). A loss is recorded and decided, not hidden.
- Capability-absence test; leak-delta tests; `scripts/determinism-oracle.sh` over stage A.

### S6 — The artifact on disk (2–3 weeks)

Serialise stage A's result (§2's table) under
`~/.march/cas/stdlib-v1/<compiler identity, stdlib digest, target, flag set>/`.

- **Verify mode:** `MARCH_STAGED=verify` runs stage A in process as well and requires the same
  program-unit IR and the same diagnostics as with the loaded artifact. Here byte identity **is**
  expected: same staged pipeline, computed or loaded. One CI job runs the native suite this way.
- **Tiered build, as the JIT's prelude does:** when no artifact exists for this compiler, compile
  with today's whole-program path and start the artifact build detached, behind a lock file. The
  compiler developer's loop (rebuild the compiler, run one test) never waits for a whole-stdlib
  build. Cost reference: the JIT's whole-stdlib prelude took about a minute to build at `-O1` on
  4 vCPUs.
- **Two artifacts from the start:** normal and test mode (`--test`), at `--opt 0` and `--opt 2`.
- **Fallbacks to the whole-program path:** stdlib shadowing (`bin/main.ml:4416-4471`), hot reload
  and `--compile-so`, `--rc-trace`, `--debug-info`, sanitizer builds, JS/WASM.

### S7 — Default on; ship it (1 week)

Staged is the default for eligible builds; release archives carry the artifact per target;
`forge clean --cas` removes it; `march query key --stdlib` prints its key. CI keeps one job on
the whole-program path while fallbacks exist.

### S8 — Later

- **S8a, staging below the stdlib, for larger programs** (§1.1). On forgepm the dependencies are
  ~31% of the emitted code and most of the ~11 s typecheck, as much as the stdlib, so this is the
  first S8 item, not a someday item. After S7 the stdlib is out of the edit loop and user code is
  what's left. Apply the same stages per package: forge dependencies as
  their own artifacts (keyed on the dependency's sources and the stdlib artifact), then the
  project's `lib/` as one artifact that `forge test` reuses when only test files changed. The
  boundary rules of §3 are the same ones, applied to a package instead of the stdlib, so S4's
  per-full-name collision rule must not be stdlib-specific. forgepm is the design corpus.
- **The app's own code** is the last third on forgepm (34%) and can't be precompiled, since it's
  what is being edited. Past S8a, the remaining lever is per-module work inside the app: the parent
  plan's memo layer (§12) for typecheck and lowering, and a module-level split for codegen.
- `--opt 2`: baseline-4 §6 found no measurable loss from a two-object split in a small sample.
  Gate: 5× medians on `bench/fib`, `tree_transform`, `list_ops`, `binary_trees`; over 3% → ThinLTO
  for the core, else `--opt 2` keeps the whole-program path.
- JS and WASM artifacts.
- **Per-module artifacts**, if rebuilding the whole stdlib on every stdlib edit hurts stdlib
  development. The module graph has no cycles and a median fan-out of 2 (baseline-4 §10), so it
  is possible; decisions that are stdlib-global (single-use counts across modules) would have to
  become module-local first.

## 5. Correctness strategy

| Risk | Guard |
|---|---|
| A stdlib decision depends on the program | Structural: stage A never sees it (S5 onward). In S3: the key is the IR text |
| Stage B mishandles a bodiless callee | S4.3 accessors checked against today's facts; S5 suite + oracle corpus, diagnostics compared |
| Artifact differs from what stage A computes | S6 verify mode, byte-identical IR and diagnostics, in CI |
| Artifact stale | Key = compiler identity + stdlib digest + target + flag set |
| Duplicate or mismatched derived symbols | Symbol table consulted before derivation; link tests over `bench/` and `test/native` |
| Two types under one name | S4.1 per-full-name collision; `types-oracle` |
| Core unit pins the whole stdlib | Tables from the reachable set; capability-absence test |
| Double release from a clone against an owning core closure | Refused in the pass (§3) |
| Performance loss from optimising the stdlib alone | Per-benchmark 3% gate in S5; S8 gate |
| Two pipelines drift apart | One pipeline with two modes: the whole-program path is stage B with an empty artifact, once S4's rules apply to both. CI runs both while fallbacks exist |
| Wire-format hashes differ between staged and fallback builds | Artifact supplies per-function hashes the fallback reproduces; a test compiles one source both ways and compares the RPC constants |

## 6. Expected results (topology leaf edit, `--opt 0`; shares of today's edit)

| After | topology edit | `test_dataframe` edit | Basis |
|---|---|---|---|
| today | 100% (12–15 s) | 100% (6–7 s) | measured |
| S1 | ~95% | ~90% | measured costs of the three items; the fixed refinement cost is a larger share of the smaller program |
| S3 (stdlib unit hits) | ~62–65% | ~75% | prototype: stdlib-part `clang -c` is 4.0 of 4.3 s and 1.6 of 1.8 s |
| S7 | ~25–35% | ~35–45% | front end, the program's share of TIR, emit and clang, artifact load, process overhead. An estimate: nothing here has been built |

S7 alone reaches §1.1's 3 s target for test binaries of this size, and gets close for
topology-sized programs. For larger programs the remaining time is mostly user code, which is what
S8's package staging is for.

**forgepm, `forge build` after a one-line edit** (rough estimates from baseline-4 §12's stage
times and origin shares; nothing built):

| After | time | main saving |
|---|---|---|
| today | ~150 s | |
| S1a | ~25–45 s | check: per-file re-parse, warnings cache, possibly folded into compile |
| S1a + stdlib typecheck cache restored | ~23–43 s | stdlib typechecked from cache again |
| S3 + S7 (stdlib staged) | ~17–20 s | the stdlib's ~30% of TIR, emit and clang |
| S8a (dependencies staged) | ~10–12 s | the dependencies' ~31%, and their typecheck |
| app per-module work | open | forgepm's own ~34% |

The 3 s target is out of reach for an app this size without the last row. S1a is where most of
the time goes today, and it's days of work.

For reference, the JIT with its cached prelude runs a hello program in 2.5 s end to end on the
same machine. Each step re-measures with `scripts/compile-time-bench.sh` into a new dated baseline.

## 7. Effort

| Step | Estimate |
|---|---|
| S1 | days |
| S2 | 2–3 weeks |
| S3 | 1–1½ weeks |
| S4 | 4–6 weeks |
| S5 | 4–6 weeks |
| S6 | 2–3 weeks |
| S7 | 1 week |

About six weeks to the gate, four to five months in all. The first draft said three months; the
review added the collision redesign, three body stages, the summary accessors and the table
redesign.

## 8. Open decisions

1. ~~**Go criterion 2**~~ (parent §3): answered 2026-12-02, §1.1. Go, for local recompiles and
   `forge test` start-up on larger programs, with a 3 s target.
2. **The checkpoint after S3.** S1–S3 are cheap, low-risk and useful alone, but they don't reach the
   target. S4–S7 change how the language resolves names and how every pass sees callees. Confirm
   S3's measured numbers against the prototype's before starting S4.
3. **Collision semantics** (S4.1): reserving every stdlib type name is a language change.
4. **Externs that force a stdlib type Boxed:** shim or reject.
5. **Optimisation at the boundary:** store three body stages so Hof_spec and owned clones keep
   working across it, or stop those at the boundary and accept what the benchmarks show.
6. **Shipping:** build on first use only, or also in release archives.
7. **Debug, sanitizer and RC-trace builds:** own artifacts, or the whole-program path for good.

## 9. Evidence

`specs/plans/incremental-codegen-cas-baseline-4.md`; scripts in
`specs/plans/backend-object-cache-prototype/`.
- Stage shares (§1); clang is two thirds of the `--opt 0` back end; linking is 0.14 s.
- 93% of topology's IR is reachable from monomorphic stdlib functions (§10).
- A text-level split into stdlib and user objects links and runs, output identical on six
  programs. The prototype copied whole-program tables into both objects, so it did **not** test
  the table design of §3.
- Only a leaf edit leaves the stdlib's IR text unchanged today; the other differences are
  program-wide counters, then `Single_use_inline` and the collision set (§5).
- No measurable `--opt 2` slowdown from a two-object split in a small sample (§6).
- ~8% of front-end and TIR time is user code; the TIR optimiser runs at every `--opt` level (§9).
- The JIT builds a whole-stdlib prelude (45.8 MB of IR) in about a minute and then runs hello in
  2.5 s; it does not support actor programs (§10).

## 10. Review record

### First draft, reviewed 2026-12-02 against the source (independent read)

Six blockers, four should-fixes, one note; all folded in above.
1. **Tables pin the stdlib.** `@march_fn_table` and the drop tables take the address of every
   function a unit defines, so a core unit would defeat `--gc-sections` and capability-by-absence.
   → tables from the reachable set (§3, S2).
2. **Duplicate derived symbols.** A stdlib-alone compile instantiates every generic the stdlib uses
   itself, under the same deterministic names stage B would mint. → the symbol table (§2).
3. **The collision rule was not expressible.** Collision is keyed by short name; the REPL's frozen
   set is a different rule from the one the draft cited it for. → per-full-name status (S4.1).
4. **Stored bodies at the wrong stage.** Owned clones and Hof_spec clone pre-RC bodies. → three
   body stages, or stop at the boundary (§2, §8.5).
5. **The list of program-dependent stdlib decisions was incomplete:** `has_frames`, actor message
   tags, interface resolution inside stdlib bodies, and every decision that differs between a
   pruned and a whole stdlib. → staging as the argument instead of a list (§2); whole stdlib as
   the universe.
6. **The exit test and verify mode proved the wrong things.** Core IR equal across programs in the
   whole-program pipeline says nothing about a whole-stdlib compile; byte identity against the
   whole-program path cannot hold because of inlining. → in-process staging as the reference (S5),
   byte identity only between computed and loaded artifacts (S6).

Should-fixes: analyses that treat a bodiless callee as harmless, and the full summary list (§2,
§3); the JIT is a precedent for stage A only (§2); lowering state missing from the interface (§2,
S4.5); the binary cache key and remote hashes (§3). Note: enforce the owning verdict in the pass
(§3).

Also changed by measurement the same day: the per-program share is ~7% of IR, not 38%, because the
stdlib demands most specialisations itself, so the draft's specialisation cache (old S7) is
dropped; seconds replaced by shares after a 30% machine drift; the IR-keyed object cache moved
ahead of the staging work as the early deliverable, with a gate after it.

**Verified correct by the review:** every §3 anchor from the first draft; the stdlib typechecks,
lowers and monomorphises alone; Borrow is callee-decided; Mono names no longer depend on
typechecker variable ids.

**Not yet verified:** Cprop, Fold, Join_points, Beta_adt, Simplify and Known_call internals (they
look body-local from their entry points); `Vectorize_check` and `Native_map_inline` internals;
`Tir_verify`'s known-callee rule; `march query`; `--test` roots; ctor descriptor tables; whether
orphan impls on stdlib types are accepted; whether REPL fragments agree with the prelude's borrow
modes. S4.3 is where each gets checked.

## 11. Follow-ups (not blockers)

- `type_closure_hashes` (`lib/cas/pipeline.ml`) may miss module-declared types, and constructor
  order is not hashed though tags are declaration indices (`serialize.ml:385-397`). If either is
  real, today's post-TIR binary key can serve a stale binary. Needs a red test before a todo.
- Provenance gaps: drop glue, closure drops and actor glue record none; ~3 200 lowered functions
  have no span. S3's partition needs the first fixed.
