# Precompiled stdlib — implementation plan

**Date:** 2026-12-02 (first written as the backend object cache plan; retargeted the same day)
**Status:** measurement done (`specs/plans/incremental-codegen-cas-baseline-4.md`, §§1–9). S1 can
start now. S2 onward waits on the open decisions in §8.
**Parent:** `specs/plans/incremental-codegen-cas-plan.md`, Part B. This plan replaces its B2–B5
path (per-function TIR keys, an N-unit object cache) with a different target: compile the stdlib
**once**, not once per program. Where the two disagree, this file is newer. Line anchors are from
2026-12-02.

## 1. Why change the target

Today every compile re-does all the stdlib work the program reaches: typecheck environment load,
lowering, monomorphisation, the TIR passes including the optimiser, LLVM emission and clang. For
`examples/topology_app` (156 lines of March, 54 stdlib modules reached) a one-line edit at
`--opt 0` costs **11.8 s** on the 4-vCPU baseline-4 machine. User code accounts for about **1 s**
of it:

| | front end + TIR | emit | clang | total |
|---|---|---|---|---|
| user code | ~0.5 s | ~0.1 s | 0.27 s | **~0.9 s** |
| stdlib, not specialised (same in every program, in principle) | ~3.5 s | ~1.0 s | ~2.2 s | **~6.7 s** |
| stdlib generics specialised for this program | ~1.7 s | ~0.7 s | ~1.6 s | **~4.0 s** |
| fixed per compile (refinement setup) | ~0.7 s | | | ~0.7 s |

(Front end and TIR from baseline-4 §9, by node share; emit and clang split by IR bytes, §2–3.
Estimates, not a per-function measurement.)

The plan before this one cached the **stdlib object file** keyed on its IR text. That removes the
clang part of the two stdlib rows (~3.8 s) and leaves ~5.9 s of stdlib work on every edit. A
precompiled stdlib removes the whole middle row, and makes room for a specialisation cache
that removes most of the third.

It also helps where the object cache cannot: **cold builds** (every new project and every
compiler upgrade compiles the stdlib again today) and every program in a project, not only the one
being edited.

## 2. Target architecture

Three parts, linked into one binary:

```
┌──────────────────────────────┐   built once per (compiler, stdlib sources, target, flag set),
│ 1. stdlib core artifact      │   shipped with releases or built lazily into ~/.march/cas
│    - libmarch_std.a          │   monomorphic stdlib functions, -ffunction-sections
│    - std.tir                 │   their post-pipeline TIR (inlinable bodies) + summaries
│    - std.generic.tir         │   generic stdlib bodies, post-lower, for specialisation
│    - std.iface               │   typecheck env (today's get_stdlib_tc_env cache), kinds,
│                              │   ctor tags, collision set, atom names, cap use per fn
└──────────────────────────────┘
┌──────────────────────────────┐   per program; cached by IR text (S4), later keyed by
│ 2. specialisation unit       │   (generic impl hash, type args) (S7)
│    stdlib generics at this   │
│    program's types, owned    │
│    clones, HOF specs on user │
│    lambdas, drop/eq glue     │
└──────────────────────────────┘
┌──────────────────────────────┐   per program, every edit
│ 3. user unit + shared unit   │   user functions; main, tables, cap markers
└──────────────────────────────┘
```

A compile with the artifact: typecheck the user module against `std.iface`; lower the user module;
monomorphise user code plus the generic stdlib bodies it reaches, with core functions as externs
that carry their summaries; run the TIR passes on user code and specialisations only; emit units
2 and 3; link with `libmarch_std.a` (the linker's `--gc-sections` drops what the program doesn't
use).

This is how Rust's std, GHC's base and OCaml's stdlib work: compiled code for monomorphic
functions, plus inlinable or generic bodies for the caller to specialise. The March REPL/JIT
already does a version of it: it lowers the whole stdlib once, compiles it to a cached `.so`
(`lib/jit/repl_jit.ml:2033-2060`, `Llvm_repl.emit_fns_fragment`), and freezes the collision
set so later fragments agree with it (`collision_set.ml:58-75`). It runs with `repl:true` (no
unboxing, uniform closures), so the AOT version must go further.

**Why the key can be coarse.** The old path's hard problem was an open-ended list of
whole-program inputs for a per-function key (old §2). Here the artifact's key is just compiler
identity, stdlib source digest, target and flag set. That is sound **only if the stdlib's compiled
code depends on nothing in the user program**. Making that true is S3, the core of this plan.

## 3. What has to change: stdlib-local decisions

Today these whole-program decisions let user code change stdlib code (found by the 2026-12-02
source check; three were observed in baseline-4 §5). Each needs a rule that depends on the stdlib
alone:

| Decision | Today | Stdlib-local rule | User-visible effect |
|---|---|---|---|
| Collision set | Computed from all `tm_types` short names (`collision_set.ml:27-57`); a user type named like a stdlib type makes the stdlib type colliding: Boxed, globally tagged, qualified impl names (`kind.ml:136`, `llvm_toplevel.ml:1112-1154`, `lower.ml:144-170`) | Stdlib types' collision status, tags and layout are fixed from stdlib types alone (the REPL's `frozen` set). A user type that shares a short name with a stdlib type is the one that gets qualified and globally tagged | A user type named like a stdlib type may be Boxed where today it isn't. Check against `test/errors` and the collision tests |
| Constructor tags | Collision tags from a counter over `tm_types` (`llvm_toplevel.ml:1112-1154`) | Stdlib types numbered in the artifact; user collision tags start after the stdlib's range | none |
| Unboxing of stdlib types | A user extern mentioning a stdlib type forces it Boxed (`kind.ml:121-127`) | Stdlib types' kind fixed in the artifact. A user extern that needs a Boxed form of an unboxed stdlib type gets a boxing shim at the call | FFI calls with such types pay a conversion |
| `Single_use_inline` | One reference in the whole program (`single_use_inline.ml:14-17, 181-240`) | Inside the stdlib: count stdlib references only. A user call never inlines a core function's impure body (it may inline pure ones through `std.tir`) | Possible small loss in user code calling single-use stdlib helpers |
| `Drop.owning_apply_fns` | Verdict per closure type from every allocation site (`drop.ml:991-1060`) | Stdlib closure types: verdict from stdlib sites only, recorded in summaries. User code allocating a stdlib closure type must match it (owning if the summary says owning) | none expected; leak tests decide |
| `Hof_spec` budget | 16 clones per HOF, in `tm_fns` order (`hof_spec.ml:101, 163-167`) | Separate budgets: the artifact's own, and the program's for user call sites | none |
| `record_to_typename` | Last record with a shape wins (`mono.ml:1621-1628`) | Stdlib records' structural dispatch fixed in the artifact; user records resolve after them | A user record shaped like a stdlib record no longer takes over stdlib dispatch (today's behaviour looks like a bug) |
| `Fold.has_user_not` | A user top-level `not` changes folding everywhere (`fold.ml:49-50`) | Applies to user code only | none |
| Borrow, escape, purity, native-vec ABI, mutual-TCO membership | Callee-decided, so already local; but read by callers | Exported as per-function summaries in `std.tir` | none |
| Capability markers | From `called_syms` of the whole emission | Each core function's capability use recorded in the artifact; the program emits markers for the core functions it reaches (call graph through summaries) | `forge cap inspect` unchanged |
| Atom, function and drop tables | One per module, filled during emission | One per unit, registered at startup (runtime keeps lists; see S2) | none |

S3 lands these one at a time, each behind its own switch first, with `ir-oracle` diffs reviewed
and the benchmarks run. A rule that loses performance gets the benchmark result recorded and a
decision before it becomes the default.

## 4. Steps

```
S1 cheap wins (any time) ─────────────────────────────────────────────────────┐
S2 emitter units (byte-identical at N=1) ──► S4 IR-keyed unit cache ──┐       │
S3 stdlib-local decisions ────────────────► S4 hits across programs  ─┴─► S5 skip stdlib TIR work ──► S6 ship the artifact
                                                                           S7 specialisation cache
                                                                           S8 --opt 2, other targets
```

### S1 — Cheap wins that help every compile (days; independent)

Small programs gain most here, since a precompiled stdlib barely helps them.
- **Atom-table scan:** 0.2 s per compile (`specs/todos/2026-12-02-atom-table-reference-scan.md`).
- **Stdlib env cache key:** `get_stdlib_tc_env` marshals and MD5s the whole stdlib AST on every
  compile to build its key (0.07–0.1 s, baseline-4 §9). Key on the stdlib files' digests and
  compiler identity instead.
- **The fixed ~0.7 s refinement cost.** A 6-line program pays it too, with stdlib bodies already
  skipped. Profile it first; file what it finds.
- Optional: the OCaml GC setting (`o=200` saved ~0.6 s for +17% peak RSS). A decision, not a fix.

### S2 — Emitter units (2–3 weeks, 4 PRs; byte-identical at N=1)

Needed by everything after it: the binary is linked from several objects. The design is the old
plan's P1, unchanged:
- `Llvm_toplevel.emit_module` (`llvm_toplevel.ml:1636-2559`) becomes `prepass` / `emit_unit` /
  `emit_shared`; `unit_ir` carries what the finaliser reads today from global accumulators and
  text scans (atom names, `called_syms`, `rec_shape_globals`, fn-table entries, `hr_so_slots`).
- Every unit's ctx is built from the **whole** prepass (`top_fn_*` tables, `k_table`, `ctor_info`):
  a unit that registers only its own functions builds `$clo_wrap` from use-site types, the
  documented SIGSEGV class (`llvm_emit.ml:493-516`). Cross-unit `declare`s use the real `k_table`,
  not `fn_declare_str`'s `Kind.empty` (`llvm_toplevel.ml:655-671`).
- **No program-wide counter may reach a unit's text** (baseline-4 §5): emitter SSA names, block
  labels (`case_br<N>`, `sched_yield<N>`, `tco_cont<N>`), `@.str<N>`, and TIR temporaries (the
  inliner's `_i<N>`, Drop's `$df<N>`) become per-function or per-unit.
- Runtime registries that keep one slot become lists: the function table
  (`march_fn_table_register`, `march_runtime.c:2470`, one end bound per unit), RC-trace sites
  (`:206`), and the native atom namer gets the JIT's registry fallback. Drop registrations go one
  per unit via `@llvm.global_ctors`. Capability markers and `@main` live in the shared unit.
- On-demand helpers (`$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*`) become `linkonce_odr`
  under N>1, as the REPL's are (`llvm_ctx.ml:1221-1237`).
- **Guard:** `scripts/ir-oracle.sh` zero diff at N=1 (prove red first); full suite. PRs: prepass
  record; finaliser inputs into `unit_ir`; runtime registries with C tests; `emit_shared`.

### S3 — Stdlib-local decisions (3–5 weeks; one PR per row of §3)

**Exit test, the precondition for everything after:** the core unit's emitted IR is
**byte-identical across different programs**. Corpus: topology, the `bench/` programs, the
Map/Sort program and the atom/panic program from the prototype, plus the seven edit kinds from
baseline-4 §5 (`specs/plans/backend-object-cache-prototype/exp2.sh` becomes a test). Today
37 of 39 shared functions already match across two programs (baseline-4, after renumbering), so
the gap is narrow but real.

Each row's PR: the new rule behind a switch; red test showing user code changed stdlib IR before;
`ir-oracle` diff reviewed; `scripts/types-oracle.sh` for the collision row; benchmarks
(`bench/tree_transform`, `list_ops`, `binary_trees` compiled at `--opt 2`) within 3%; then default
on and the switch removed.

### S4 — IR-keyed unit cache (1–1½ weeks)

The old plan's P2, now a stepping stone. Emit three units (core, specialisations, user), and cache
each unit's object under `BLAKE3(unit .ll text ++ compiler identity ++ cc identity ++ flags)` in
`~/.march/cas/objects-v1/` (global tier). Sound by construction: a key on the exact IR text cannot
serve a stale object.

With S3 done, the core unit's text is the same in every program, so this already behaves like a
lazily built precompiled stdlib **for clang**: the first program on a machine compiles it, every
later program and edit reuses it. Expected on topology at `--opt 0`: ~11.8 s → ~8.6 s on a
leaf edit (the core unit's ~2.2 s of clang, plus the specialisation unit's ~1.6 s when it also
hits).

Guards as the old P2: N=1 vs split output on the `test_oracle` corpus and `bench/`; link every
`bench/*.march` and `test/native` fixture split; behaviour tests for panic location, atom names
across units, and leak deltas with closures and records allocated in both units.

### S5 — Skip the stdlib's TIR work (3–4 weeks)

Build the artifact's TIR half: run the pipeline once over the stdlib alone (as the REPL does, with
S3's rules), and store `std.tir` (post-pipeline bodies plus summaries: borrow modes, escape
`may_retain`, purity, `native_vec_param_idxs`, mutual-TCO groups, kinds, capability use) and
`std.generic.tir` (post-lower generic bodies). Per program, the pipeline then runs over user code
and the specialisations it demands; core functions are externs that carry summaries.

What changes in the passes: each pass that reads a callee's facts reads the summary for a core
callee instead of its body; Mono reads generic bodies from `std.generic.tir`; Perceus owned clones
of core functions are built from `std.tir` bodies into the specialisation unit; the TIR inliner
may inline a core function's body from `std.tir` under its usual rules.

**Verify mode** (`MARCH_STDLIB_VERIFY=1`, one CI job over the native suite): run the old
whole-program pipeline as well, and require the same emitted IR for the user and specialisation
units and the same summaries. A difference is an artifact bug, reported with the function and
the fact that differed.

**Fallbacks to today's whole-program path:** stdlib module shadowing (`MARCH_LIB_PATH` or the
entry shadowing a stdlib module, `bin/main.ml:4416-4471`), `--compile-so` / hot reload (whole-program
slot numbering), `--rc-trace`, `--debug-info`, sanitizer builds, JS/WASM until S8.

Expected on topology at `--opt 0`: ~6 s per leaf edit (front end ~1.4 s, user + specialisation
TIR ~2 s, emit ~0.8 s, clang ~1.9 s). Cold builds drop by the stdlib core's share too.

### S6 — Ship the artifact (1 week)

Build on first use into `~/.march/cas/stdlib-v1/<key>/` (lazily, like the runtime archive,
`lib/cas/runtime_archive.ml`) and in the release build per target, so `forge toolchain install`
brings it. One artifact per flag set that changes code: opt level, sanitize, test mode, target.
`forge clean --cas` removes it; `march query key --stdlib` prints its key and inputs.

### S7 — Specialisation cache (2 weeks)

The specialisation unit is now the largest per-edit cost (~4 s on topology). Key each
specialisation on (generic body's impl hash, type arguments' layout hashes, the summaries it reads)
and cache its post-pipeline TIR and object code by bucket. Verify mode as in S5. Expected
topology leaf edit: ~3 s. Start only if S5's numbers show specialisations still dominate.

### S8 — `--opt 2` and other targets

At `--opt 2` the core is compiled once at `-O2`. The cost is LLVM inlining of core code into user
code. Baseline-4 §6 found no measurable loss in a small sample. The gate: 5× medians on
`bench/fib`, `tree_transform`, `list_ops`, `binary_trees`, monolithic vs artifact; over 3% → try
ThinLTO summaries for the core (`-flto=thin`), else `--opt 2` keeps the whole-program path. JS and
WASM targets get artifacts after native is stable.

## 5. Correctness strategy

| Risk | Guard |
|---|---|
| Stdlib code still depends on the program after S3 | S3's exit test: core-unit IR byte-identical across programs and edit kinds, run in CI |
| Artifact stale for its inputs | Key = compiler identity + stdlib digest + target + flags; S5 verify mode in CI |
| A pass reads a callee fact that isn't in the summaries | Verify mode compares emitted IR and summaries against the whole-program path |
| Units disagree on ABI, tags, repr | Tags and kinds fixed in the artifact; cross-unit declares from the real `k_table`; link tests and behaviour tests |
| `linkonce_odr` helper copies differ | Debug check: hash each helper's text per unit, fail on a difference |
| A program-wide table assumed in one object (atom, fn table, drop registration) | S2 moves every finaliser input into `unit_ir`; behaviour tests, not only link tests |
| Performance loss from optimising the stdlib without the program | S3 per-row benchmarks; S8 gate |
| Semantic change from the collision rule | Collision tests, `test/errors` corpus, `types-oracle`; documented in `specs/lang/` and `CHANGELOG.md` |

## 6. Expected results (topology leaf edit, `--opt 0`, baseline-4 machine)

| After | Estimate | Main saving |
|---|---|---|
| today | 11.8 s | |
| S1 | ~11 s | atom scan, env key, part of refinement setup |
| S4 | ~8.6 s | core and specialisation clang reused |
| S5 | ~6 s | core TIR and emission skipped |
| S7 | ~3 s | specialisations reused |

Estimates come from baseline-4's measured stage times and the proportional split in §1; each
step re-measures with `scripts/compile-time-bench.sh` into a new dated baseline file.

## 7. Effort

| Step | Estimate |
|---|---|
| S1 | days, independent |
| S2 | 2–3 weeks (4 PRs) |
| S3 | 3–5 weeks (one PR per decision) |
| S4 | 1–1½ weeks |
| S5 | 3–4 weeks |
| S6 | 1 week |
| S7 | 2 weeks, conditional |
| S8 | conditional |

About three months of work to S6. S2 and S3 can run in parallel. S4 is the first step users feel.

## 8. Open decisions

1. **Go criterion 2** (parent §3): who sits in the edit loop, with which command, and what latency
   would change how they work. S1 doesn't need it; S2 onward does.
2. **The collision rule change** (§3, first row) changes which type gets qualified and Boxed when a
   user type shares a stdlib type's short name. It needs a language decision, recorded in
   `specs/lang/`.
3. **Extern boxing shims** (§3) versus rejecting externs that force a stdlib type Boxed.
4. **Shipping:** build the artifact lazily on first use only, or also ship it in releases (larger
   download per target).
5. Whether `--rc-trace`, `--debug-info` and sanitizer builds get their own artifacts or keep the
   whole-program path.

## 9. Evidence

From `specs/plans/incremental-codegen-cas-baseline-4.md` (prototype scripts in
`specs/plans/backend-object-cache-prototype/`):
- clang is two thirds of the `--opt 0` back end; linking is 0.14 s.
- The stdlib is 95% of topology's IR: 52% monomorphic functions, 38% specialised generics, 10%
  drop/eq glue.
- A text-level split into stdlib and user objects links and runs correctly, output identical on six
  programs, once capability markers are defined in one object.
- Only a leaf edit leaves the stdlib's IR text unchanged today; most other differences are
  program-wide counters (S2's job), the rest are §3's decisions (`Single_use_inline` and the
  collision set observed).
- Splitting at `--opt 2` showed no measurable slowdown in a small sample.
- Front end + TIR: ~0.5 s of ~6.4 s is user code; the TIR optimiser runs at every `--opt` level and
  is the largest TIR cost (~2 s).

## 10. Follow-ups (not blockers)

- `type_closure_hashes` (`lib/cas/pipeline.ml`) may miss module-declared types (bodies spell them by
  short name, `type_base` is keyed by qualified name), and constructor order is not hashed though
  tags are declaration indices (`serialize.ml:385-397`). If either is real, today's post-TIR
  whole-binary key can serve a stale binary. Needs a red test before a todo.
- `Join_points.jp_counter` is process-global and never reset (`join_points.ml:140-143`); it makes
  IR text depend on what ran earlier in the process (REPL, LSP). S2 removes it with the other
  counters.
- Provenance gaps: drop glue, closure drops and actor glue record no provenance; ~3 200 lowered
  functions have no span. S4's partition needs the first fixed.
