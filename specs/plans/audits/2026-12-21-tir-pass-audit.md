# TIR pass audit on forgepm (package C1)

Date: 2026-12-21. Package C1 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`; it sizes
Phase 6 of `specs/plans/incremental-compiler-plan.md` and ranks the candidates for package C3.
Measurement and reading only: no pass was changed, and the stamps used were temporary
(`2026-12-21-tir-pass-audit-data/stamps.patch`, not applied to the tree).

## Summary

- **forgepm's `forge build` is a hot-reload build.** Its `forge.toml` has a `[hot-reload]` section,
  so forge passes `--hot-reload Forgepm --signing-pubkey …`. Under hot reload the pre-mono prune,
  the early DCE, `Hof_spec` and owned clones are all off (`contract_pipeline.ml`, the four
  `hot_reload = None` gates), so every pass up to the first optimiser round runs on the whole
  program plus the whole stdlib: 489,847 TIR nodes reach the optimiser, against 232,025 for the same
  program without the flag. The TIR window costs 1.7 times the compiler CPU of the non-hot-reload
  compile. The plan and Phase 7 treat hot reload as a rare third mode; for this application it is
  the mode every build runs in.
- TIR (lowering to just before emission, hash walks included) is **25% of the compile** as forge
  runs it, 17% without hot reload, 32% on `examples/topology_app`. Type inference plus refinement
  is 47% and 57% on forgepm.
- The optimiser runs **all five rounds** on forgepm (both modes) and on topology_app, and on
  forgepm it has not converged when the cap stops it. Rounds 4 and 5 change 3 and then 1 function
  of 5,641 and cost 8–13% of TIR.
- The second hash walk (`add_hdef`) is 0.9–3.5% of TIR (0.2–1.1% of the compile). The walk nobody
  listed is larger: an unconditional `hash_fn_def` over every **pre-opt** function (the "RPC
  admission hashes"), 1.7–5.8% of TIR, plus a fallback that hashes the same pre-opt definitions
  again.

## Conditions

| | |
|---|---|
| Compiler | `origin/main` at `ab4245abc`, plus `stamps.patch` |
| forgepm | `e91544d`, dependencies at the locked versions (M0's set) |
| Machine | Apple M3 Max, 14 cores, shared with about eight other sessions |
| Load average (1 min) at the start of each timed run | 13–26 for 19 of 21 runs, about 50 for two |
| Runs | 7 per configuration, interleaved (hot-reload, no hot-reload, topology, repeat) |
| Warm | stdlib AST and type-environment caches warm; the artifact caches (`.march/cas/artifacts-v2` in the project and in `HOME`) deleted before every run so the compile always runs |

Each stamp recorded wall time, the compiler process's CPU time (`Sys.time`) and allocated words.
Tables give the **median of seven runs per window, as a share**. "Of TIR" is the window's CPU
divided by the CPU of the whole TIR window (the first stamp after `typecheck` through the last one
before `Llvm_emit.emit_module`). "Of compile" is the window's wall time divided by the whole
compile's wall time, clang and link included. Wall and CPU medians of each window agree within
about 2%, so the load did not move the shares. The absolute seconds in the data files are not a
baseline.

Metrics were off for the timed runs (`MARCH_AUDIT_NO_METRICS=1`): the existing `--timings` stamps
compute `Tir_metrics.of_module` before reading the clock, so with metrics on each window is charged
a whole-module walk. Counts come from separate runs.

## Part 1. Timing

### Whole compile

| | forgepm, as `forge build` runs it (hot reload) | forgepm, no hot reload | topology_app |
|---|---|---|---|
| front end (parse … `typecheck` stamp) | 47.9% | 58.4% | 15.9% |
| of which `infer` | 29.8% | 34.0% | 6.5% |
| of which `refine` | 17.0% | 23.0% | 8.3% |
| **TIR, lowering to the last stamp before emission** | **24.9%** | **17.0%** | **32.1%** |
| LLVM emission | 9.4% | 8.9% | 15.8% |
| clang and link | 16.7% | 15.8% | 33.8% |
| TIR nodes entering `Opt.run` | 489,847 | 232,025 | 128,412 |
| top-level functions entering `Opt.run` | 19,752 | 9,097 | 4,766 |
| functions emitted | 6,171 | 5,641 | 3,218 |

The command forge runs for forgepm (captured with a wrapper script in the toolchain's `bin/`):

```
march --compile -o <out> --opt 0 --hot-reload Forgepm --signing-pubkey <key> \
      --ffi-c native/oidc_rs256.c lib/forgepm.march
# env: MARCH_LIB_PATH=<58 dependency directories> MARCH_DEP_GRANTS=.forge/dep-grants-<hash>
#      MARCH_STDLIB=<toolchain>/stdlib MARCH_SANITIZE_TIMEOUT=5
```

"No hot reload" is the same command without the two hot-reload flags: what a project without a
`[hot-reload]` section gets.

### Every window

Each cell is "share of TIR / share of compile". A dash means the window does not run in that mode.

| window | forgepm, hot reload | forgepm, no hot reload | topology_app |
|---|---|---|---|
| lower: `Lower.lower_module` | 6.5% / 1.6% | 12.0% / 2.1% | 10.2% / 3.3% |
| lower: rewrites after it (net scope, mock dispatch, vectorize mark, `Auth_rt`, `Auth_native`) | 3.2% / 0.8% | 5.6% / 1.0% | 0.2% / 0.0% |
| TRMC | 1.5% / 0.4% | 2.6% / 0.4% | 1.3% / 0.4% |
| DCE 1: `Dce_pre_mono.prune` | – | 0.8% / 0.1% | 0.6% / 0.2% |
| mono | 2.9% / 0.7% | 2.7% / 0.4% | 4.5% / 1.5% |
| `Html_dps` | 1.7% / 0.4% | 1.6% / 0.3% | 0.0% |
| fusion (`Fusion.run`, `run_nativearr`) | 0.5% / 0.1% | 0.3% / 0.1% | 0.4% / 0.1% |
| policy audit (`after_fusion` hook) | 1.4% / 0.4% | 1.0% / 0.2% | 0.5% / 0.1% |
| defun | 0.9% / 0.2% | 0.6% / 0.1% | 0.6% / 0.2% |
| DCE 2: early `Dce.prune_unreachable` | – | 0.6% / 0.1% | 0.6% / 0.2% |
| `Collision_set.compute` + `Kind.build` | 0.0% | 0.0% | 0.0% |
| `Portable.check` | 1.2% / 0.3% | 0.7% / 0.1% | 0.6% / 0.2% |
| HOF specialisation (`Hof_spec.specialize`) | – | 0.8% / 0.1% | 0.8% / 0.2% |
| `Known_call`, `Beta_adt`, `Join_points.run_pre`, `Simplify` before Perceus | 0.7% / 0.2% | 0.7% / 0.1% | 0.7% / 0.2% |
| borrow | 7.0% / 1.7% | 5.9% / 1.0% | 4.7% / 1.6% |
| Perceus (with owned clones where on) | 8.4% / 2.1% | 6.1% / 1.2% | 6.1% / 1.9% |
| **drop** | **14.0% / 3.5%** | 4.7% / 0.8% | 5.3% / 1.7% |
| escape | 2.0% / 0.5% | 1.1% / 0.2% | 0.9% / 0.3% |
| capability attribution (`before_opt` hook) | 1.7% / 0.4% | 2.3% / 0.4% | 2.9% / 0.9% |
| `Opt.run` round 1 | 10.5% / 2.6% | 8.3% / 1.4% | 8.6% / 2.8% |
| `Opt.run` round 2 | 3.5% / 0.9% | 7.6% / 1.3% | 8.2% / 2.7% |
| `Opt.run` round 3 | 3.4% / 0.8% | 7.9% / 1.3% | 8.2% / 2.6% |
| `Opt.run` round 4 | 3.4% / 0.9% | 6.0% / 1.0% | 6.4% / 2.0% |
| `Opt.run` round 5 | 4.3% / 1.1% | 5.9% / 1.0% | 6.4% / 2.1% |
| **`Opt.run`, all rounds** | **25.1% / 6.2%** | **35.8% / 5.8%** | **37.9% / 12.0%** |
| DCE 3: final `Dce.prune_unreachable` | 0.5% / 0.1% | 0.8% / 0.1% | 0.8% / 0.3% |
| `Vectorize_check`, `Native_map_inline`, `Hof_spec.redirect_unboxed`, `Kind.rebind` | 0.3% / 0.1% | 0.4% / 0.1% | 0.5% / 0.2% |
| alloc-contract (`Alloc_contract.check`) | 2.6% / 0.7% | 4.0% / 0.7% | 2.9% / 0.9% |
| pre-opt hash walk ("RPC admission hashes", before `cas-hash`) | 3.7% / 0.9% | 1.7% / 0.3% | 5.8% / 1.9% |
| `cas-hash` (`Pipeline.hash_module`) | 1.5% / 0.4% | 2.9% / 0.5% | 6.9% / 2.2% |
| **second hash walk (`add_hdef` over `h_sccs`)** | **0.9% / 0.2%** | **3.5% / 0.6%** | **3.5% / 1.1%** |
| pre-opt fallbacks after it (`__rpc_stub` loop, "pass 2") | 1.9% / 0.5% | 1.1% / 0.2% | 0.9% / 0.3% |
| hot-reload tables (`hr_slot_hashes` 5.1%, `hr_store_sources` 0.7%, `hr_canon_type_sigs` 0.4%, `hr_abi_sigs` 1.0%, sig table and manifest 2.0%, to emit 0.6%) | 9.8% / 2.4% | 0.1% / 0.0% | 0.0% |
| LLVM emission (outside the TIR total) | – / 9.4% | – / 8.9% | – / 15.8% |

Notes on reading it:

- **The three hash windows are small and noisy against each other.** Each is 0.09–0.19 s of CPU,
  and a major GC slice landing in one moves it by a third. Read "second hash walk" as "about the
  cost of `cas-hash` itself", which is what the code says: `add_hdef` calls `Hash.hash_fn_def` on
  each function `Pipeline.hash_module` has just hashed with the same call (`pipeline.ml:165`).
- **All hashing after the pipeline** (pre-opt walk, `cas-hash`, `add_hdef`, fallbacks): 8.0% of
  TIR with hot reload, 9.2% without, 17.1% on topology_app. Only `cas-hash` is always read.
- `Collision_set` and `Kind.build` are free. `Provenance.sweep` runs inside each `snap` and is
  folded into the windows; it does one table lookup per function and no body walk.
- The compile path runs the pipeline once. The check-path stamps (`check-lower`, `check-pre-opt`)
  never appeared in a `--compile` run.

### The optimiser

`Opt.run` takes no `--opt` level: `--opt` reaches only clang. Every native build that does not pass
`--no-opt` runs the same loop.

**Rounds that run: 5 of 5** on forgepm with hot reload, forgepm without it, and topology_app.

What each round leaves (forgepm, no hot reload; top-level functions before the round: 9,097; nodes:
232,025):

| round | functions after | nodes after | functions whose body differs from the round's input | passes that reported a change |
|---|---|---|---|---|
| 1 | 6,176 | 229,181 | 2,929 | inline, single-use-inline, cprop, fold, simplify, dce |
| 2 | 5,686 | 232,594 | 845 | inline, single-use-inline, cprop, fold, dce |
| 3 | 5,641 | 232,552 | 134 | inline, single-use-inline, cprop, fold, dce |
| 4 | 5,641 | 232,534 | 3 | cprop, fold, dce |
| 5 | 5,641 | 232,530 | 1 | cprop, fold, dce |

Round 5 still changed something, so `Opt.last_converged` is false: **forgepm does not reach the
fixed point; the cap ends the loop.** `test/test_snapshots.ml` ("A6: Opt reaches its fixed point")
asserts convergence on its three snapshot programs only.

The other two configurations:

| | forgepm, hot reload (19,752 fns, 489,847 nodes in) | topology_app (4,766 fns, 128,412 nodes in) |
|---|---|---|
| round 1 | 6,506 fns, 215,660 nodes | 3,433 fns, 123,599 nodes; 1,338 changed |
| round 2 | 6,199 fns, 216,866 nodes | 3,223 fns, 125,658 nodes; 319 changed |
| round 3 | 6,171 fns, 216,733 nodes | 3,218 fns, 125,641 nodes; 18 changed |
| round 4 | 6,171 fns, 216,731 nodes | 3,218 fns, 125,639 nodes; 1 changed |
| round 5 | 6,171 fns, 216,727 nodes | 3,218 fns, 125,639 nodes; 0 changed |

What rounds 4 and 5 do on forgepm: one constant per round moves one step down a chain that
inlining created in round 3. In `Forgepm.DownloadTrace.stop`, round 4 turns
`let t = 1500 in if 0 > t then 0 else t` into `if false then 0 else 1500`, and round 5 turns that
into `1500`. `Cprop` substitutes the literal, `Fold` evaluates the comparison, and only the next
round's `Fold` sees a literal scrutinee. The other two functions round 4 touches are HTML templates
with the same shape (`if false then html_render(…) else IOList.Empty`).

Cost of the rounds (share of TIR / share of compile):

| | forgepm, hot reload | forgepm, no hot reload | topology_app |
|---|---|---|---|
| rounds 4–5 | 7.7% / 1.9% | 12.0% / 1.9% | 12.9% / 4.1% |
| rounds 3–5 | 11.1% / 2.8% | 19.9% / 3.2% | 21.1% / 6.7% |

Inside `Opt.run`, summed over the five rounds:

| pass | forgepm, hot reload | forgepm, no hot reload | topology_app |
|---|---|---|---|
| `Dce.run` | 9.3% / 2.3% | 14.0% / 2.4% | 16.0% / 5.2% |
| `Single_use_inline` | 8.0% / 2.0% | 10.6% / 1.8% | 10.4% / 3.3% |
| `Inline` | 3.2% / 0.8% | 3.7% / 0.6% | 3.7% / 1.2% |
| `Known_call` | 1.6% / 0.4% | 2.0% / 0.3% | 2.7% / 0.9% |
| `Cprop` | 1.1% / 0.3% | 1.8% / 0.3% | 2.1% / 0.7% |
| `Join_points`, `Fold`, `Simplify`, `Fusion.run_struct` together | 2.0% / 0.5% | 3.6% / 0.6% | 3.2% / 0.9% |

`Dce.run` and `Single_use_inline` are three quarters of a late round. Both redo a whole-module
analysis every round whether or not anything changed: `Dce.run` recomputes the impure-function
fixpoint and reachability from the roots; `Single_use_inline` recounts every reference in the
module.

### topology_app against baseline-4 section 9

Baseline-4 (2026-12-02, a 4-vCPU x86 container) reported seconds; these are its seconds as shares
of its 5.0 s TIR total, beside today's shares on the M3. Its last window ends at the `cas-hash`
stamp, so today's column stops there too and the walks after `cas-hash` are listed separately.

| window (baseline-4's grouping) | baseline-4 | today |
|---|---|---|
| lower | 10% | 10.4% |
| TRMC + DCE + mono | 5.6% | 6.4% |
| fusion, defun | 1.4% | 1.5% |
| HOF spec … Perceus | 11.2% | 13.6% |
| drop, escape | 3.8% | 6.2% |
| `Opt.run` + DCE | 45.6% | 38.7% |
| alloc-contract, `cas-hash` (pre-opt hash walk included) | 23.2% | 15.6% |
| after `cas-hash`: `add_hdef` and the fallbacks | not in its total | 4.4% |
| capability attribution hook | not separated | 2.9% |

The optimiser is still the largest window, and all five rounds still run. The alloc-contract window
fell by about a third, which is the lazy allocation facts
(`specs/progress/2026-12-03-lazy-allocation-facts.md`). What is left of it is described in Part 3,
item 6.

## Part 2. Scope table

Read from the source at `ab4245abc`. "Unrelated G" means a function that neither calls nor is
called by F, directly or through other functions. Line numbers are for that commit.

### Passes in pipeline order

| pass | scope | reads beyond the function | can an unrelated G change F's output, and how | module-level state |
|---|---|---|---|---|
| `Lower.lower_module` | whole module: pre-scans, then one body at a time, then post-passes that fold entry-module `let` initialisers into users and prepend the launch call | typechecker `type_map`; collision set; interface impls (`_iface_methods`); alias tables; `_current_module_fns`; with lazy bodies, `Dce.root_names` and `Dce_pre_mono.walk` reachability | yes: a new type sharing a short name changes impl-symbol and constructor qualification (`lower.ml:170-172`); an entry function named like a builtin is renamed; under lazy lowering reachability decides whether F is a body or a stub; `tm_fns` order moves when a body triggers a stdlib module load. Fresh names do not leak (temps restart per function) | about 30 tables in `lower_state.ml`, reset at entry. Not reset: `_current_module_fns`, `fn_owner_tbl` (reset only when the grants digest changes), `Lower_types.type_params`, `record_type_params`, `Collision_set.frozen` |
| `Trmc.transform_module` | per function | `tm_types` through a `Kind.build` per function; `Migrate_msg_pins` | no, except through a type definition | `trmc_ctr`, reset per top-level function |
| `Dce_pre_mono.prune` (DCE 1) | whole program, from roots; bodies untouched | every name each body mentions; `Mono.implicit_callees` (the impl set); roots | presence only: a G that mentions an interface method keeps every impl of it; the first root turns fail-open into a real root set | none |
| `Mono.monomorphize` | whole-program worklist from monomorphic functions, `main`, migrate functions | callee signatures and bodies (cloned); caller demand; the impl set (`iface_methods`, `stdlib_impl_syms`, `derived_impl_syms`); the record-shape map; a `Kind` table over `tm_types` | yes: F exists only if demanded; `return_position_single_impl` resolves only while the program has exactly one non-stdlib impl (`mono.ml:1175-1192`), so an unrelated impl un-resolves F's call; two impls under one short type name reroute the call to a dispatch sentinel; same-shape records: last in `tm_types` wins; a specialisation takes its first enqueuer's substitution; the 512-specialisation cap is per generic across all callers; `tm_fns` order is worklist order | `Dispatch_registry.table`, `pruned_names`, `repr_table`: reset per run. `stdlib_impl_syms`, `derived_impl_syms`: reset by Lower, not by Mono |
| `Html_dps.run` | per candidate function after a whole-module candidate fixpoint and its own impure-function fixpoint | callee bodies (cloned into `g$hbslotN`); callee candidacy; purity | yes: one counter numbers every symbol and local it mints, so any earlier candidate renumbers F; purity or candidacy of a transitive callee | `counter` (`html_dps.ml:44`), **never reset** |
| `Fusion.run` | per function | list constructors from `tm_types`; callee names only | no | `gensym_ordinals`, reset per run |
| `Fusion.run_nativearr` | per function after a wrapper-table pre-scan | wrapper bodies; lazily, the whole-module impure-function fixpoint | yes: `na_ctr` numbers `$nafuse_*` names across all functions | `na_ctr`, reset per run |
| `Defun.defunctionalize` | per function after collecting top-level names | the set of top-level, builtin and extern names | narrowly: a free name in F that G now defines becomes a direct call and is no longer captured | none |
| early `Dce.prune_unreachable` (DCE 2) | whole program, from roots | bodies of reached functions; implicit edges to drop functions; `Dispatch_registry` rows | presence only | none of its own; reads `Dispatch_registry` |
| `Collision_set.compute`, `Kind.build` | the type list; no functions | `tm_types`, `tm_externs`, `Migrate_msg_pins` | only through types: a same-short-name type boxes both and changes constructor tags; an extern naming a type disables its unboxing | `Collision_set.frozen` (REPL prelude), `Migrate_msg_pins` (reset in Lower) |
| `Portable.check` | whole-program fixpoint; diagnostics only | callee parallel-position summaries; `Kind` | no | none |
| `Hof_spec.specialize` | whole module: candidates, then call sites in reachable functions, then a worklist of clones | callee bodies (cloned); apply-function signatures; reachability | yes: the 16-clone budget is per callee and spent in `tm_fns` order, so G calling the same callee with other lambdas can leave F's call unredirected; reachability decides whether F is rewritten | none of its own; writes `Provenance.table` |
| `Known_call.run` | per function after collecting apply functions with a non-concrete signature | callee signature | no | none |
| `Beta_adt.run` | per function | nothing | no | none |
| `Join_points.run_pre` | per function, repeated until no function changes | nothing | names only: `$jp<N>_…` from one counter | `jp_counter` (`join_points.ml:140`), **never reset** |
| `Simplify.run` | per function | one fact: does a top-level `not` exist | only by adding or removing `not` | none |
| `Borrow.infer_module` | whole-module monotone fixpoint over parameter modes | callee **modes**, never bodies; caller arguments within the same call group; `tm_types`; `Kind` | not through the fixpoint (flips are one-way and only add flips; order independence was not proved here). Through types, or by G joining F's call group | `_scalar_only`, `_variant_decls`, reset per run |
| `Perceus.perceus_owned` | per function after module pre-scans; then a queue of owned clones | callee borrow modes; callee return types; `oc_useful` (a least fixpoint over eligible callees); callee pre-RC body, to build a clone; `Kind`, collision set, extern names | names and positions: `$rc_N` comes from one counter for the module; a clone `f$own<positions>` exists only if some caller asks for it, and is numbered and placed in request order. F's own redirect decision does not depend on G | `_rc_fresh_ctr`, `fn_ret_tys`, `Clo_flags.table`, all reset per run |
| `Drop.run` | per function after module pre-scans, plus demand-driven drop functions | the borrow map; **allocation sites of each closure type in every function** (decides an apply function's rewrite); `tm_types`, `Kind`, collision set | yes: one counter (`env.ctr`) names every temporary in every function and every drop body; one `__drop$<type>` per type for the module, created on first demand, ordered by first demand | none (a fresh `env` per run) |
| `Escape.escape_analysis` | per function after the whole-module retention fixpoint | callee retention summaries; `Kind` | no | none |
| `Inline.run` (each round) | per function after a pre-scan of candidates: pure, at most 50 nodes, not recursive, not a hot-reload boundary | callee bodies (copied); callee size, purity, recursion | the decision no; binder names yes: `gensym` numbers `<name>_i<N>` across the module, the rounds and the process | `gensym` counter (`inline.ml:150`), **never reset**, shared with `Single_use_inline`. `boundary_config`, set and cleared per `Opt.run` |
| `Single_use_inline.run` (each round) | whole-program analysis, then per function | callee body; **reference counts over the whole module**; DCE roots; externs; `Dispatch_registry` | yes: G adding or removing a second reference to F's callee flips the decision; a G whose dotted name ends like a bare callee name makes resolution ambiguous; a root added or the last one removed | shares `gensym`; reads `Inline.boundary_config`, `Dispatch_registry.table` |
| `Cprop.run` | per function | nothing | no | none |
| `Fold.run` | per function | the `not` fact | only through `not` | none |
| `Fusion.run_struct` | per function | nothing | no | `gensym_ordinals`, reset |
| `Dce.run` (each round) | per-function dead-`let` removal against the whole-module impure-function fixpoint, then reachability from roots | purity of transitive callees; roots; `Dispatch_registry` | presence through reachability; F's body only through a transitive callee's purity | none of its own |
| final `Dce.prune_unreachable` (DCE 3) | whole program, from roots | as DCE 2 | presence only | none |
| `Vectorize_check.check` | per function after collecting apply functions; every body is scanned for markers | apply-function signatures | no | none |
| `Native_map_inline.run` | per function; appends `$mapfast$` clones | apply-function signature and body (cloned) | F's body no; the set and order of appended clones depend on all functions | none of its own |
| `Hof_spec.redirect_unboxed` | per function after collecting unboxable apply functions | apply-function signature and body (cloned) | no (clones are appended sorted by name) | none |
| `Alloc_contract.check` | per function; the allocating and retaining sets are whole-program fixpoints, lazy, forced only for a declared obligation, a NoAlloc policy, `--report-contracts` or the LSP | declarations; transitive callees when forced | no; never rewrites TIR | none |
| `Pipeline.hash_module` | per call group (Tarjan in `tm_fns` order), dependencies first | callee hashes from earlier groups; base hashes of every type reachable from the signature and body | no for one function's hash; the module key concatenates group hashes in list order, so it depends on `tm_fns` order | none (`Serialize`'s canonicalisation refs are saved and restored per call) |

### The three DCE runs

All three compute reachability from the roots from scratch, and so does `Dce.run` in every
optimiser round; none keeps a reachable set. Roots: `main` and `*.main`, setup and migrate
functions, `tm_exports`, `tm_tests`; if that is empty and `fail_open` holds, every function. DCE 1
and 2 add pins (`extra_roots`, `remote_ref_hashes` targets, RPC stubs, policy-tagged and annotated
functions) through `tm_exports`. Reachability also follows `Dispatch_registry` rows, a global that
the last `Mono` run left behind, so it is not a function of the module alone.

Together the three cost 0.5% of TIR with hot reload (only the third runs), 2.2% without, 2.0% on
topology_app. The expensive DCE is the fourth one, `Dce.run` inside the optimiser: 9–16%.

### Phase 6's assertions

| assertion | verdict |
|---|---|
| Borrow is an optimistic fixpoint with SCC-based flips (`borrow.ml:1609-1645`) | Right in substance; the lines have moved. The loop is `borrow.ml:1750-1783`, the SCC rule (`loop_carried_flips`) 1554-1626. Every parameter starts borrowed; each sweep visits **every function of the module** and flips a parameter to owned on an owning use; flips never revert. Call groups (Tarjan over direct calls) are computed once and used only as a filter: when f calls g in the same group, g's borrowed parameter becomes owned unless the argument is derived from f's own borrowed parameters. So a function's modes depend on its transitive callees' modes always, and on callers only inside its own group. The work unit today is the module, not the group |
| Purity is a call-graph fixpoint (`purity.ml:194-212`) | Correct. `impure_fns_of_module` re-walks every not-yet-impure body each iteration. Its callers are `Dce.run` (every optimiser round) and `Fusion.run_nativearr` (lazy); `Html_dps` has its own copy. **Perceus does not read it.** `Inline` and `Single_use_inline` use the non-transitive `Purity.is_pure` |
| Escape retention is a call-graph fixpoint (`escape.ml:358-369`) | Correct (`may_retain_table`, 287-373). A callee not defined in the module always retains. The `borrow_map` argument is accepted and no longer consulted |
| Mono's rewriting reads the impl set, the record-shape map and the collision set | Impl set and record-shape map: yes. **Collision set: not directly.** `mono.ml` never calls `Collision_set`; it reaches Mono through the `Kind` table (used for a representation check and field types) and through impl symbol names that Lower already qualified. Collision routing is detected from the impl rows. Missing from Phase 6's key: **"the program has exactly one non-stdlib impl of this interface"** (`return_position_single_impl` and the `$single_impl$` fallback), a whole-program fact that any new impl changes; and the 512-specialisation cap, which is shared by all callers of a generic |
| `Dispatch_registry` is global | Correct (`dispatch_registry.ml:26`), reset at the start of each `Mono.monomorphize`. Readers: `Dce.reachable_fns`, `Single_use_inline`, `Llvm_emit` |
| DCE runs three times, all from roots | Correct, with a fourth inside the optimiser run up to five times. Under hot reload only the third and the in-optimiser one run |
| `Inline` and `Single_use_inline`, up to five rounds at `--opt 0` | Correct, and on forgepm the cap is what stops it. `Single_use_inline`'s decision for one call depends on every other reference in the program; `Inline`'s depends only on the callee |
| Caller-demanded clones (Perceus owned clones, `Hof_spec` clones) are derived functions | Correct. Also derived and demanded by other functions: `__drop$<type>` functions (first releaser or allocator of the type), `Html_dps` slot clones, `Native_map_inline`'s `$mapfast$` clones. `Hof_spec`'s 16-clone budget per callee makes one caller's result depend on other callers |

### Module-level state that outlives a compile

For the server (Phase 6, "into the parent") and for the sibling counter work:

- Never reset: `Inline.gensym` (shared with `Single_use_inline`), `Join_points.jp_counter`,
  `Html_dps.counter`. Names minted from them depend on every earlier compile in the process. CAS
  hashes do not see binder names (the serializer alpha-normalises); emitted alloca names do.
- Reset per run but numbered across the module, so an edit to one function renumbers later ones:
  Perceus `$rc_N`, Drop's `env.ctr`, `Fusion.na_ctr`.
- Reset by a different pass than the one that reads them: `Mono.stdlib_impl_syms` and
  `derived_impl_syms` (by Lower), `Migrate_msg_pins` (by Lower, read by `Kind` and TRMC),
  `Dispatch_registry` (by Mono, read by DCE, `Single_use_inline`, the emitter), `Provenance.table`
  (by Lower, written by several passes; entries for functions DCE removed are never evicted).
- Process lifetime: `Lower_state._current_module_fns`, `fn_owner_tbl`, `Lower_types.type_params`,
  `record_type_params`, `Collision_set.frozen`.

Not determined: whether `Lower_state._default_dispatch`, `_scope_locals`, `_poly_let_uses` and
`Lower_expr.panic_site_lowering` are reset; what `Fusion.run_nativearr`'s `depth` table is keyed
on; `Perceus_liveness`, `Perceus_elide` and `Perceus_fbip` were searched for top-level state and
cross-function lookups (none found) but not read line by line.

## Part 3. Candidates for C3, largest saving first

Shares are of the TIR window, then of the whole compile, for forgepm as `forge build` runs it
unless a column says otherwise. Benchmarks are from `bench/`, run compiled at `--opt 2` as
`specs/benchmarks.md` prescribes.

1. **Prune before Perceus under hot reload.**
   - Cost: the hot-reload TIR window uses 1.7 times the CPU of the non-hot-reload one. Subtracting
     the hot-reload tables, which stay, the excess is about 32% of the hot-reload TIR window, 8% of
     the compile. `drop` alone is 14.0% against 4.7%: it rewrites 14,902 functions and adds 4,850 drop
     functions, and the first optimiser DCE then removes 13,246 of the 19,752.
   - Cheaper version: run a reachability prune under hot reload with the roots the first `Dce.run`
     already uses plus the slot functions, before Borrow. The first optimiser round's DCE drops
     those functions anyway; this only moves the cut ahead of the four most expensive passes.
     `Hof_spec` and owned clones stay off.
   - What could break: the hot-reload tables hash pre-opt functions the optimiser eliminated
     (`hr_slot_hashes ~pre_opt`, the fallbacks), and a deploy compares node and patch function by
     function, so the kept set must be the same in a node build and its `--compile-so` patch (the
     `dlsym_failed offers` failure recorded in `bin/main.ml` is this class). `Single_use_inline`
     counts references, so removing dead callers earlier can change what it inlines.
   - Run-time check: this changes no kept code unless `Single_use_inline`'s counts move;
     `list_ops` and `tree_transform`, plus the two-node hot-deploy scenarios, which are the real
     guard.

2. **The optimiser's later rounds.**
   - Cost: rounds 4–5 are 7.7% / 1.9% (12.0% / 1.9% without hot reload, 12.9% / 4.1% on
     topology_app). Rounds 3–5 are 11.1% / 2.8% (19.9% / 3.2%, 21.1% / 6.7%).
   - Worth it at `--opt 0`? **Rounds 4 and 5: no.** They fold one constant in each of 3 functions
     and then 1, of 5,641; node count moves by 18 and 4 of 232,552. **Round 3: hardly.** It changes
     134 functions, removes 45, and nets 42 nodes. Round 2 removes 490 functions (8% of what is
     emitted and handed to clang) and stays.
   - Cheaper version, in order of safety: (a) keep the fixpoint and carry a set of functions
     changed in the previous round; the per-function passes (`Join_points`, `Known_call`, `Cprop`,
     `Fold`, `Simplify`, `Fusion.run_struct`) visit only those, and a round in which `Inline` and
     `Single_use_inline` changed nothing skips `Dce.run`'s reachability. Output is identical. (b)
     Let `Fold` see through the `let`-bound literal `Cprop` just substituted, so the chain above
     closes in one round and forgepm converges in three or four. (c) Cap at three rounds for dev
     builds.
   - What could break: (a) nothing observable if the changed set is right; the IR oracle proves it.
     (b) and (c) change emitted code, so IR-oracle diffs are expected and the convergence test in
     `test/test_snapshots.ml` needs a look.
   - Run-time check for (b) and (c): `list_ops` and `list_ops_nested` (closure and HOF inlining),
     `tree_transform` (reuse after inlining), `fib`.

3. **`Dce.run` and `Single_use_inline` inside each round.**
   - Cost: `Dce.run` 9.3% / 2.3% (14.0% without hot reload, 16.0% on topology_app);
     `Single_use_inline` 8.0% / 2.0% (10.6%, 10.4%). Largely the same seconds as item 2: these two
     are three quarters of a late round.
   - Cheaper version: compute the impure-function set once per `Opt.run` and update it for
     functions whose bodies changed; run reachability only after a round that inlined something;
     keep `Single_use_inline`'s reference counts between rounds and adjust them for changed
     functions.
   - What could break: a stale purity verdict deletes a `let` with an effect; a stale reference
     count inlines a function that has two callers (duplicated code, not wrong code) or keeps a
     dead one.
   - Run-time check: output should be identical; `binary_trees` and `tree_transform` as a sanity
     run.

4. **The hot-reload tables.**
   - Cost: 9.8% / 2.4%, of which `hr_slot_hashes` is 5.1%. Hot-reload builds only, which for
     forgepm is every build.
   - Cheaper version: `hr_slot_hashes` and `hr_canon_type_sigs` serialise and hash each function
     again in canonical-type-variable form; take both forms from one serialisation, or cache the
     canonical hash beside the base hash item 5 retains.
   - What could break: slot identity between a node and its patch; a wrong hash makes a deploy
     stage too much or miss a changed function.
   - Run-time check: none in `bench/`; the two-node deploy scenarios and `test_cas`.

5. **The hash walks around `cas-hash` (this is C2).**
   - Cost: pre-opt walk 3.7%, `add_hdef` 0.9%, fallbacks 1.9%: 6.5% / 1.6% together (6.3% / 1.1%
     without hot reload, 10.2% / 3.3% on topology_app).
   - Cheaper version: have `Pipeline.hash_module` keep the `Hash.hash_fn_def` result it computes at
     `pipeline.ml:165` so `add_hdef` reads it. Build the pre-opt tables only when the program
     contains a `remote_ref_hashes` call or an `__rpc_stub` function or hot reload is on: without
     those nothing reads them. Let fallback "pass 2" reuse the pre-opt walk's result instead of
     hashing the same definitions again. Delete `rpc_sig_hashes`, which is written and never read.
   - What could break: RPC admission hashes must match between separately compiled client and
     server; the reload slot hash must stay non-transitive.
   - Run-time check: none; `test_cas`, `test_cas_b7`, the RPC-constant test, `march query key`.

6. **`Alloc_contract.check`.**
   - Cost: 2.6% / 0.7% (4.0% / 0.7% without hot reload, 2.9% / 0.9% on topology_app), allocating
     nothing.
   - Why: the declaration list has one entry per function in the program, stdlib included, and
     `decl_of` scans it linearly for each emitted function, in two passes. On forgepm that is
     about 6,000 lookups over about 12,000 entries, twice.
   - Cheaper version: index the declarations by base name once; or filter them to the ones that
     carry a form before the scan, since only those can match.
   - What could break: with duplicate base names `List.find_opt` returns the first; the index must
     keep that.
   - Run-time check: none.

7. **Borrow as a worklist.**
   - Cost: 7.0% / 1.7% (5.9%, 4.7%).
   - Cheaper version: after the first sweep, revisit only the callers of functions whose modes
     flipped, instead of every function.
   - What could break: a missed revisit leaves a parameter borrowed that should be owned, which is
     a use-after-free or a leak.
   - Run-time check: `tree_transform`, `binary_trees`, `list_ops`; ASAN before calling it done.

Not candidates for C3, with the reason:

- **Lowering**, 9.7% / 2.4% (17.6% without hot reload). It is Phase 4's lowering memo. Of it,
  3.2–5.6% on forgepm is the rewrites after `lower_module` (`Auth_rt` frames and grants,
  `Auth_native`), which is near zero on topology_app and may be worth its own look.
- **Perceus and Drop** on reachable code, 6% and 5%: their cost follows the program's size.
- **The three from-root DCEs as one maintained set**: 0.5–2.2% in total.
- **Capability attribution** (1.7–2.9%), **the policy audit** (0.5–1.4%), **`Portable.check`**
  (0.6–1.2%), **`Html_dps`** (1.7% on forgepm): small, and each is a whole-module walk that mostly
  finds nothing.

## Contradictions with the plan and with Phase 6

1. forgepm's `forge build` runs under `--hot-reload`, so the "normal" pipeline the plan reasons
   about (pre-mono prune, early DCE, `Hof_spec`, owned clones) is not the one its headline
   application uses. C2's "skip table construction only when all consumers are inactive" saves
   nothing there for the hot-reload tables.
2. C2 names `add_hdef` as the repeated walk. It is the smallest of three: the unconditional
   pre-opt "RPC admission hashes" walk before `cas-hash` and the pre-opt fallback after it cost
   more, and one of the two tables the first walk fills is dead.
3. Phase 6 keys a Mono specialisation on the impl set, the record-shape map and the collision set.
   Mono does not read the collision set; it does read "exactly one non-stdlib impl exists", which
   is not in the key.
4. Phase 6 describes Borrow's unit as the call group. The algorithm's unit is the module; groups
   only filter one of its two flip rules. The dependency structure Phase 6 wants (callees' modes,
   plus callers inside the group) is what the code computes.
5. Phase 6 proposes one maintained reachable set for the three DCEs. They are cheap; the DCE that
   costs is `Dce.run` inside the optimiser, which the phase lists under cross-function
   optimisation without naming its cost.
6. The plan's section 1 puts TIR and the whole-program hash at about 27% of a forgepm compile
   (2026-12-02). Today it is 25% with hot reload and 17% without, and inference plus refinement is
   47–57%.
7. Three counters that mint names are never reset between compiles in one process
   (`Inline.gensym`, `Join_points.jp_counter`, `Html_dps.counter`); Phase 6's count of module-level
   tables does not separate these from the ones that are reset.

## Commands

`$W` is the compiler worktree, `$S` a scratch directory, `$H=$S/home` a private `HOME`.

```
# compiler, with the temporary stamps
git -C $W fetch origin && git -C $W checkout origin/main          # ab4245abc
git -C $W apply specs/plans/audits/2026-12-21-tir-pass-audit-data/stamps.patch
cd $W && dune build --root . @install && dune build --root . bin/main.exe

# private toolchain "audit": bin/march is a wrapper that logs argv and MARCH_*/FORGE_* env
# to $S/march-invocations.log and then execs $W/_build/default/bin/main.exe
mkdir -p $H/tmp $H/.march/cas $H/.march/versions/audit/bin
cp -R /Users/80197052/code/m0-home/.march/cas/{deps,packages,tarballs,sources} $H/.march/cas/
ln -s $W/stdlib $H/.march/versions/audit/stdlib; ln -s $W/runtime $H/.march/versions/audit/runtime
ln -s $W/_build/default/forge/bin/main.exe $H/.march/versions/audit/bin/forge

# forgepm
git -C /Users/80197052/code/forgepm worktree add $S/forgepm e91544d --detach
cd $S/forgepm && echo audit > .march-version
env HOME=$H TMPDIR=$H/tmp $H/.march/versions/audit/bin/forge deps
env HOME=$H TMPDIR=$H/tmp $H/.march/versions/audit/bin/forge build      # captures the command line

# one stamped compile (replay.sh in the data directory); 7 runs per mode
replay.sh hr-t1   hr   MARCH_AUDIT_NO_METRICS=1     # as forge runs it
replay.sh nohr-t1 nohr MARCH_AUDIT_NO_METRICS=1     # without the two hot-reload flags
replay.sh hr-metrics hr MARCH_AUDIT_OPT=1           # counts, node counts, per-round change report

# topology_app, staged as scripts/compile-time-bench.sh stages it
mkdir $S/topo && cp $W/examples/topology_app/{topology.toml,forge.toml} $S/topo/ \
  && cp -R $W/examples/topology_app/src $S/topo/src
(cd $S/topo && env HOME=$H TMPDIR=$H/tmp PATH=$H/.march/versions/audit/bin:$PATH forge topology check)
cd $S/topo && rm -rf .march/cas/artifacts-v2 $H/.march/cas/artifacts-v2 && \
  env HOME=$H TMPDIR=$H/tmp MARCH_AUDIT=1 MARCH_AUDIT_NO_METRICS=1 \
  $W/_build/default/bin/main.exe --timings --compile -o $S/out/topo --opt 0 \
  --topology .forge/topology.json src/topology_app.march 2> $S/runs/topo-t1.err

# tables
analyze.py hr; analyze.py nohr; analyze.py topo
```

With `MARCH_AUDIT=1` each `--timings` stamp prints
`[audit] <wall s> <cpu s> <words allocated> <major collections> <label>`. Labels starting `a:` are
the temporary ones. `MARCH_AUDIT_OPT=1` prints, per optimiser pass, whether it set `changed` and
whether its output is structurally equal to its input, and per round how many functions differ.

## Data

`2026-12-21-tir-pass-audit-data/`:

- `forgepm-hot-reload.tsv`, `forgepm-no-hot-reload.tsv`, `topology_app.tsv`: every window, median
  CPU and wall seconds, shares, allocation, and each run's load average. Seconds are for
  reproducing the shares, not a baseline.
- `stamps.patch`: the temporary stamps, node counter and optimiser change report.
- `replay.sh`, `analyze.py`: the run and table scripts, with the scratch paths replaced by `$S`
  and `$W`.

No stamp is proposed as a permanent addition here: the ones around the hash walks belong to C2,
which adds its own, and the rest were only needed to split windows for this audit.
