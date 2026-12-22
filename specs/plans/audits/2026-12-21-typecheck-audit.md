# Typecheck audit: where forgepm's check and compile time goes, and what a cached typecheck layer must carry

Date: 2026-12-21. Packages E1 and A3a of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`.
Compiler: `origin/main` at `ab4245abc`. Corpus: forgepm at `e91544d` (app 119 files / 24,268 lines; dependencies
227 files / 62,058 lines; stdlib 144 files / 86,862 lines).

This is a measurement and reading document. No compiler change is part of it. All `file:line` anchors are from
`ab4245abc`.

## 1. Answers

1. **Compile is the longer of the two today, by about 1.1x.** Median wall of six warm runs: compile 38.3 s, check
   34.5 s (ratio 1.11; median of the six pairwise ratios 1.18). The runs were sequential and interleaved, at load
   averages between 14 and 58, so the seconds are not a baseline; the ratio and the shares below are the result.
   The 2026-12-03 finding that check was the longer one no longer holds.
2. **Typechecking is not dominated by inference.** `check_module_core` is 41% of `march check`'s CPU and 36% of the
   compiler process's CPU in a compile. Of that, 81% (check) and 76% (compile) is one thing: the whole-program
   capability-row fixpoint, solved again from nothing for every module that has an import to judge
   (`check_module_needs` Check 4, `typecheck_caps.ml:1023`). Actual inference of the dependencies and the app is
   about 6 to 7% of the run.
3. **A third of `march check` is `resolve_imports`**, called once per listed file (116 times), each call walking the
   whole search path. Compile calls it once (0.9%).
4. **The three largest typecheck sub-passes by share of the run** (check / compile, CPU):
   1. the per-module capability-row fixpoint inside pass 2: 33.3% / 27.0%;
   2. the rest of pass 2, which is the inference itself: about 6.4% / 6.3%;
   3. the final capability-row fixpoint (`fn_capability_rows_tbl`): 0.7% / 0.9%.
   Everything else in `check_module_core` is at or below 0.3% each (entry `check_module_needs` is 0.7% in compile).
5. **Inventory size.** `Typecheck.env` has 94 fields, 48 of them mutable containers. `lib/typecheck/` has 65
   module-level mutable cells. 20 groups of cells outside it are filled by, or as a side effect of, typechecking.
   By replay policy, over all 179 entries: restore from the layer 61, recompute on top 18, invalidate (belongs in
   the layer key) 11, nothing to replay 89. See section 4 for the split per table.
6. **What contradicts the plan** is in section 6. The short form: layering the dependencies' typecheck removes
   about 13% of a run, not the "6.5 s to 2 to 2.5 s" the plan estimates, because the app's modules still force the
   whole-program fixpoint; fixing the fixpoint (solve once, or incrementally) removes 27 to 33% with no layer at all.

## 2. Method

### 2.1 Setup

- Worktree of `march` at `origin/main` (`ab4245abc`), built with
  `dune build --root . bin/main.exe forge/bin/main.exe`. (A targetless `dune build --root .` also runs tests and
  was stopped.)
- A private `HOME` (`/Users/80197052/code/e1-home`) and `TMPDIR` inside it. forgepm checked out with
  `git -C /Users/80197052/code/forgepm worktree add /Users/80197052/code/e1-home/forgepm e91544d --detach`.
  The toolchain was installed as `$HOME/.march/versions/ab4245abc…` (stdlib, runtime, `march`, `forge` from this
  build; `libexec` linked from the installed v0.9.0), `.march-version` in the scratch forgepm pointed at it, the
  dependency store copied from the M0 home (`.march/cas/{deps,packages,sources,tarballs}`), then `forge deps`
  (exit 0) and `forge build` (exit 0, 16 warnings).
- `march` in that toolchain was a shim that logs its argv and `MARCH_*` environment and execs the real binary.
  `forge build` makes exactly two compiler invocations, concurrently:

  ```
  march check <116 app files>
  march --compile -o <out> --opt 0 --hot-reload Forgepm --signing-pubkey <key> --ffi-c native/oidc_rs256.c lib/forgepm.march
  ```

  both with `MARCH_LIB_PATH=<dependency lib dirs>:<app lib>`, `MARCH_DEP_GRANTS=.forge/dep-grants-<hash>` and
  `MARCH_SANITIZE_TIMEOUT=5`.

### 2.2 Instrumentation

Temporary and not committed. It is kept as a patch in the shared notes folder
(`E1-typecheck-audit-instrumentation.patch`, with `E1-run.py`, `E1-agg.py`, `E1-install.sh`).

- A new `lib/typecheck/tc_timing.ml`, on only when `MARCH_TC_TIMINGS` is set: wall and CPU stamps at every section
  boundary of `check_module_core`; per-top-level-declaration timing in pass 2, bucketed by the declaration's file
  (stdlib, dependency if the path contains `/cas/deps/`, app); accumulators around nested `check_module_needs`,
  the lazy `trans_closures` in its Check 4, `reorder_decls` and `check_exhaustiveness`.
- `bin/main.ml`: the `--timings` stamps of `compile` also print CPU; a stamp after the stdlib typecheck env is
  loaded; the same stamps added to `run_check_cmd`, with parse, desugar and `resolve_imports` accumulated over the
  listed files; one line reporting `refine_skip_stdlib_bodies` and the z3 state.
- A probe at the end of `check_module_core` counting schemes with unsolved type variables.

`march check` still has no `--timings` (`specs/todos/2026-12-21-march-check-has-no-timings.md`, filed on
`claude/bench-forgepm-corpus-b4d968`). The stamps used here were not turned into that feature: the per-file
accumulators and the typecheck sub-stamps are more than a clean `--timings` needs. The patch shows where the
stage boundaries of `run_check_cmd` are (`bin/main.ml:8150-8380`).

### 2.3 Runs

Per iteration: change one string literal in a function body of `lib/forgepm/web/pages.march` (so no artifact cache
can answer), then run the check and the compile one after the other, order alternating by iteration. The compile
is run with `--timings` and its own `-o`. Both were judged by exit code; all runs exited 0. Iteration 0 populated
the stdlib typecheck cache and is excluded; iterations 1 to 6 are the warm runs. Two further passes (`runs/b`,
`runs/c`) with extra probes gave the per-bucket split of the fixpoint and the open-variable counts.

```
E=/Users/80197052/code/e1-home
$E/install.sh                       # copy this build into $E/.march/versions/<sha>
cd $E && python3 run.py $E/runs/a 7 0      # 7 iterations, check and compile interleaved
python3 agg.py runs/a 0                    # medians and shares, skipping iteration 0
python3 run.py $E/runs/c 2 0               # per-bucket fixpoint attribution
```

Each run is `march.real <argv from the shim log>` in the scratch forgepm with
`HOME=$E TMPDIR=$E/tmp MARCH_TC_TIMINGS=1` plus the three `MARCH_*` variables `forge build` sets.

Limits of the method: the check and the compile were run one at a time, where `forge build` runs them together;
shares are of the compiler process's CPU unless marked wall; clang is a child process and shows only in wall
shares; the machine was shared with other sessions throughout.

## 3. Timing

### 3.1 Check versus compile

| iteration | check wall (s) | load | compile wall (s) | load | compile / check |
|---|---|---|---|---|---|
| 1 | 41.7 | 57.7 | 55.2 | 50.8 | 1.32 |
| 2 | 35.5 | 51.0 | 38.2 | 39.0 | 1.08 |
| 3 | 33.4 | 20.9 | 38.0 | 26.5 | 1.14 |
| 4 | 37.6 | 18.8 | 38.4 | 18.0 | 1.02 |
| 5 | 30.9 | 14.1 | 37.9 | 16.6 | 1.23 |
| 6 | 32.2 | 14.1 | 39.0 | 15.5 | 1.21 |
| median | 34.5 | | 38.3 | | 1.18 (ratio of medians 1.11) |

Median compiler-process CPU: check 32.1 s, compile 31.3 s. The two processes burn about the same CPU; the compile
is longer on the wall because of clang (16% of its wall). Seconds are at the loads shown and are not a baseline.

### 3.2 `march check`: shares of the run

Median of iterations 1 to 6. "Over" says which source the stage walks.

| stage | CPU share % | wall share % | min-max CPU share | over |
|---|---|---|---|---|
| stdlib load (AST cache) | 0.2 | 0.2 | 0.2-0.2 | stdlib, from the AST cache |
| parse + desugar + resolve-imports, per listed file | 33.2 | 34.3 | 30.4-37.7 | the 116 listed app files; each `resolve_imports` walks the whole search path (dependencies and app) |
| of which `resolve_imports` | 32.9 | | 30.2-37.4 | |
| of which parse, desugar of the listed files | 0.1, 0.1 | | | app only |
| dedup, link, prelude-collision scan (`no_shadowing`) | 0.0 | 0.0 | | dependencies and app |
| stdlib typecheck env load | 0.3 | 0.3 | 0.3-0.4 | stdlib; **cache hit** (`no_shadowing = true`) |
| `check_module_core` (seeded) | 41.1 | 39.3 | 38.6-42.4 | see 3.4 |
| refinement (`run_refine_passes`) | 18.3 | 18.5 | 16.9-19.4 | dependencies and app bodies; `refine_skip_stdlib_bodies = true`; z3 healthy |
| division/overflow, panic surface | 0.0 | 0.0 | | |
| refine tail (capability inference, precondition inference, z3 report) | 0.3 | 0.3 | 0.3-0.4 | |
| contracts (`check_contracts_needed = false`) | 0.1 | 0.1 | | not needed for this program |
| check-lower (`Lower.lower_module`) | 1.4 | 1.3 | 1.3-1.6 | stdlib, dependencies and app: 12,271 functions |
| check pre-opt pipeline | 4.4 | 4.2 | 4.0-4.6 | whole lowered program |
| cap-static (TIR capability ceiling, host scopes) | 0.4 | 0.4 | 0.4-0.5 | whole lowered program |
| after the last stamp | | 0.2 | | |

### 3.3 `march --compile`: shares of the run

| stage | CPU share % (compiler process) | wall share % | min-max CPU share | over |
|---|---|---|---|---|
| parse, desugar (entry file) | 0.4 | 0.0 | 0.3-0.4 | entry file |
| resolve-imports (once) | 0.9 | 0.7 | 0.9-0.9 | dependencies and app |
| stdlib load (AST cache) | 0.1 | 0.1 | | stdlib, from the AST cache |
| stdlib typecheck env load | 0.6 | 0.5 | 0.5-0.6 | stdlib; **cache hit** (`no_shadowing = true`) |
| `check_module_core` (seeded) | 35.6 | 29.4 | 35.0-36.1 | see 3.4 |
| refinement | 20.4 | 16.8 | 20.3-21.0 | stdlib, dependencies and app: `refine_skip_stdlib_bodies = false` under `--hot-reload` |
| refine tail | 0.3 | 0.2 | | |
| lower | 3.0 | 2.4 | 2.9-3.2 | whole program |
| mono | 1.3 | 1.1 | | whole program |
| fusion | 0.7 | 0.6 | | |
| defun | 0.7 | 0.6 | | |
| perceus | 5.3 | 4.4 | 5.3-5.5 | |
| drop | 4.3 | 3.5 | 4.2-4.4 | |
| escape | 0.6 | 0.5 | | |
| opt | 8.2 | 6.8 | 8.1-8.4 | |
| alloc-contract | 0.8 | 0.7 | | |
| cas-hash | 1.5 | 1.2 | 1.4-1.5 | |
| llvm-emit | 15.0 | 12.3 | 14.9-15.3 | |
| clang (child process) | 0.1 | 16.3 | | |
| after the last stamp (link, exit) | | 1.5 | | |

The post-typecheck stages were not split by origin of the code; they run over the linked program.

### 3.4 Inside `check_module_core`

Shares are of the whole run's CPU. In both invocations the stdlib is not typechecked (the seed env comes from the
cache), so passes 1 to 3 walk the dependencies' and the app's declarations only. The fixpoints and the grant,
bound and ceiling checks run over the capability tables of the whole program, stdlib included.

| section (`typecheck.ml`, `check_module_core`) | check % | compile % | over |
|---|---|---|---|
| resets | 0.0 | 0.0 | |
| nominal computation (`Typecheck_nominal.compute`) | 0.1 | 0.1 | dependencies and app declarations |
| JSON-derive collisions, alias shadows | 0.0 | 0.0 | |
| pass 1 and 1b (prebind) | 0.1 | 0.1 | dependencies and app |
| **pass 2** (`check_decls_with_callarity`, with reorder) | **39.7** | **33.3** | dependencies and app |
| pass 2, declarations from dependencies | 12.6 | 13.0 | 149 top-level declarations |
| pass 2, declarations from the app | 27.0 | 20.1 | 121 (check) / 117 (compile) |
| inside pass 2: per-module `check_module_needs` | 33.8 | 27.4 | 276 / 261 nested modules |
| inside pass 2: **the capability-row fixpoint it forces** (Check 4, `trans_closures`) | **33.3** | **27.0** | whole-program tables, solved 96 / 87 times |
| inside pass 2: `reorder_decls` | 0.1 | 0.1 | |
| inside pass 2: `check_exhaustiveness` | 0.0 | 0.0 | |
| deferred site sweeps (mint-cap, linear instantiation, untyped call, cap dict/impl, JSON, node send) | 0.1 | 0.1 | all recorded sites, the seed's included |
| races, retire, listener lint | 0.1 | 0.1 | dependencies and app |
| `check_module_needs` for the entry, deferred imports, cap discards | 0.0 | 0.7 | |
| **capability-row fixpoint** (`fn_capability_rows_tbl`) | 0.7 | 0.9 | whole program |
| **grant and bound checks** (main grant, fn bounds, restrict reach, dep grants, role grants) | 0.2 | 0.3 | whole-program tables |
| typecheck-side ceiling (`cap_strict_ceiling`) | 0.1 | 0.0 | |
| module capability invariants, field arities, unused imports, two-state, ghost | 0.0 | 0.0 | |
| pass 3 (non-regular types, tail calls) | 0.0 | 0.0 | dependencies and app |
| **capture analysis** (`check_capture_escapes`) | 0.0 | 0.0 | every body not in `stdlib_fns`: dependencies and app |

Split of the per-module fixpoint by where the forcing module lives (one run each from `runs/c`, CPU):

| | forcings | CPU in the fixpoint | pass 2 CPU in that bucket | pass 2 minus fixpoint |
|---|---|---|---|---|
| check, dependencies | 28 | 3.11 s | 4.30 s | 1.19 s |
| check, app | 68 | 8.27 s | 9.22 s | 0.96 s |
| compile, dependencies | 28 | 3.28 s | 4.54 s | 1.26 s |
| compile, app | 59 | 6.01 s | 6.91 s | 0.90 s |

One forcing costs about 0.11 s at this program size, and it is the same computation each time: `let trans_closures
= lazy (fn_transitive_capability_closures_tbl env)` is created per `check_module_needs` call, so the laziness saves
only the modules with no import to judge. `Cap_rows.solve` is a plain iterate-to-fixpoint over every function in
the program.

For comparison, the stdlib's own check (the cold run that fills the cache): pass 2 is 1.5 to 1.7 s CPU, with 12
forcings of the fixpoint costing 0.2 s in total, because the tables are small while the stdlib is being checked.

### 3.5 What a layer would and would not save

- A layer for the dependencies removes the dependencies bucket of pass 2: about 13% of either run. 72% of that
  bucket is the fixpoint.
- The app's modules still force the fixpoint 59 to 68 times over the whole-program tables, layer or no layer:
  20 to 26% of the run stays.
- Solving the fixpoint once per check (or once per changed table) and reusing it removes 27 to 33% of the run with
  no layer. After that, the inference a dependency layer would save is about 3.7% of the run (1.2 s of 32 s CPU),
  and the app's own inference about 3%.
- `resolve_imports` per listed file is a third of `march check` and is untouched by a typecheck layer.

## 4. Inventory

### 4.1 Facts that apply to every row

- **Seed adoption** (`typecheck.ml:15144-15153`): a seeded check builds its env as
  `{ se with errors; type_map; fn_row_bodies = Hashtbl.copy se.fn_row_bodies }`, and `type_map` is the seed's own
  table (`typecheck.ml:14903-14906`). So 46 of the 48 mutable containers, and the type map, are shared with the
  seed and mutated by the check that runs on top of it. Only `errors` is replaced and `fn_row_bodies` copied.
- **The existing stdlib cache** (`get_stdlib_tc_env`, `bin/main.ml:331-489`) stores four Marshal pieces: the env
  (`Repl.marshalable_tc_env` blanks only `import_tracker` and `import_idx`, `lib/repl/repl.ml:314-317`), the type
  map as a list, `Typecheck._counter`, `Typecheck._record_names`. The cold path goes through the same Marshal
  round trip (`bin/main.ml:481-489`). File: `~/.cache/march/stdlib_tcenv_cli_<build>_<hash>.bin`, 13.9 MB.
  The env and the type map are separate Marshal values on purpose (comment at `bin/main.ml:438-445`), which
  severs type-variable sharing between them.
- **LSP** `Typecheck_cache.derive` (`lsp/lib/typecheck_cache.ml:51-106`) copies or refreshes 45 of the 48 and
  omits `import_idx`, `net_dest_params`, `deferred_check4`, which are therefore shared with the cached base.
- **`check_module_with_env`** (`typecheck.ml:15740-15960`; REPL, JIT, shell, LSP dependencies) skips the reset
  block of `check_module_core`: it resets only `stdlib_only_call_spans` and reloads `_record_names`.
- **Replay policies used below.** *Restore*: store in the layer and load it back. *Recompute*: the check that runs
  on top rebuilds it from restored inputs. *Invalidate*: it is an input; put it in the layer key and discard the
  layer when it differs. *Nothing*: scratch, memo or hook; start empty.
- Columns "rule" (for env fields) is the proposal asked for: **shared** between the layer and the check on top,
  **copied** per use, or **reset** (fresh and empty per check).

### 4.2 `Typecheck.env`: the 48 mutable containers

`tc` = `lib/typecheck/typecheck.ml`, `caps` = `lib/typecheck/typecheck_caps.ml`, `envml` =
`lib/typecheck/typecheck_env.ml`. "Internal" in the consumers column means no reader outside `lib/typecheck`.

| field | key (span-keyed?) | producer | consumers after the check | rule | replay |
|---|---|---|---|---|---|
| `errors` | diagnostic list | every `Err.error/warning` | first result of `check_module_core`; replaced at `bin/main.ml:412`, `lib/repl/repl.ml:295,631`, `lib/jit/repl_jit.ml:1375,1459,1597,1750,2600`, `bin/shell_cmd.ml:325,395,429` | reset (and blank before Marshal: it is inside the blob today) | nothing; but see "diagnostics" in 4.5 |
| `pending_constraints` | list | `instantiate` `envml:2784` | internal; emptied at `tc:8556-8567` | reset | nothing |
| `decl_sites` | tagged names, plus a span-derived spawn key (`tc:2112`) | `tc:6781,7775,9679,9810-9826,9887` | internal (diagnostic labels and fixes) | copied; bare keys collide across packages, last writer wins | restore |
| `type_map` | **span** | about 30 sites, e.g. `tc:900,907,6128,6212,7879` | second result of the check: lowering, refinement, capture, LSP, lint, search (4.6) | copied; a shallow copy still shares type-variable cells, a deep copy is a Marshal round trip | restore |
| `vault_calls` | **span** | `tc:6200-6201` | the closure in `Vault_dispatch.stamp` (`lib/tir/lower_expr.ml:1150`, `lib/eval/eval.ml:2456`); `lsp/lib/typecheck_cache.ml:70` | copied, only together with `type_map` | restore |
| `refs` | list of call records | `tc:3741,3759,3803,5135`; `typecheck_unify.ml:1266` | `check_module_with_refs` `tc:15725` to `lib/search/search.ml:496` | reset | nothing |
| `current_decl` | one name | `check_fn` `tc:7471` | none | reset | nothing |
| `scheme_witnesses` | type-variable id list | `instantiate` `envml:2791` | `bin/emit_core_ast.ml:77`; `tc:12710` | reset; ids are valid only with `_counter` restored | nothing (re-recorded at each instantiate) |
| `inst_witnesses` | **span** (use site) | `instantiate` `envml:2793` | `bin/emit_core_ast.ml:50`; dep-grant dispatch `tc:12707` | copied if dep grants must see the layer's uses, else reset; undetermined which | restore (conservative) |
| `import_tracker` | list, entries hold a closure | `tc:10936,10993,11029,11069,11103` | internal | reset; not marshalable | nothing |
| `import_idx` | imported name | `tc:10937-11108` | internal | reset with `import_tracker` | nothing |
| `deferred_check4` | list (module, span) | `caps:2415` | internal; cleared `caps:3501-3502` | reset | nothing |
| `deferred_unused_needs` | list (module, span) | `caps:2393` | internal; cleared `caps:3522-3523` | reset | nothing |
| `pat_spans` | variable name | `tc:909` | internal | reset | nothing |
| `nonexhaustive_match_spans` | **span** list | `typecheck_exhaustive.ml:756,772` | published as `last_nonexhaustive_match_spans` (`tc:15323`): `bin/main.ml:1047`, `lib/refinecheck/refine_reflect.ml:2436`; `typecheck_modcaps.ml:331` | copied (append-only) | restore |
| `linear_ok_ids` | type-variable id | `tc:1501,7333`; `typecheck_unify.ml:992-995` | internal (`tc:1516,1663,1677`), when a dependent instantiates the layer's generics | copied | restore, with the `_counter` condition in 5 |
| `linear_generic_uses` | **span** (use site) | `instantiate` `envml:2797` | internal: `check_linear_instantiations` `tc:1671-1724`, which does not clear it | reset | nothing |
| `actor_init_sigs` | bare actor name | `tc:9883` | internal (`check_spawn_args` `tc:7128`) | copied; values hold unsolved cells a later spawn can link | restore |
| `actor_names` | actor name, bare and qualified | `tc:9448-9449` | internal (`tc:2054`) | copied | restore |
| `cap_dict_decl_sites` | list (span, …) | `tc:11142` | internal sweep `caps:3196-3224`, not cleared | reset | nothing |
| `cap_impl_sites` | list (span, …) | `tc:4506-4508` | internal sweep (ends `caps:3349`), not cleared | reset | nothing |
| `cap_dict_sites` | span list | `tc:4535` | none anywhere: written, never read | reset | nothing |
| `mint_cap_sites` | list (span, …) | `tc:4482-4483` | internal sweep `caps:3359-3402`, not cleared | reset | nothing |
| `node_send_sites` | list (**span**, callee, type) | `tc:4593` | the sweep `check_node_send_sites` refills `Json_dispatch` from it (`caps:3165-3166`) | copied, and re-swept, until `Json_dispatch` is itself in the layer | restore |
| `json_codecs` | type list | `tc:10743` | internal (`has_json_codec` `caps:3014-3018`) | copied (append-only) | restore |
| `json_cap_sites` | list (**span**, type, builtin) | `tc:4614` | the sweep `check_json_cap_sites` refills `Json_dispatch` from it (`caps:2811`) | copied, as `node_send_sites` | restore |
| `cap_closures` | function name (bare for entry-level) | `record_fn_caps` `caps:1108` | none found outside `fn_capability_closures` (`caps:3419`), which has no caller | copied (merge with prior on write) | restore |
| `own_cap_closures` | function name | `caps:1116`; removed `caps:1160` | seed of the fixpoint (`caps:271`); `bin/main.ml:731,5914,8373`; `bin/topology_gen.ml:128`; capture (`capture.ml:2047,2461`); `bin/capture_oracle.ml:27`; `lsp/lib/analysis.ml:3453` | copied; a user fn shadowing a Prelude name deletes the seed's key (`caps:1157-1163`) | restore |
| `body_cap_closures` | function name | `caps:1133` | ceiling (`tc:14315`); `bin/main.ml:8369` | copied | restore |
| `stdlib_fns` | function name | `caps:1135` | ceiling, capture (`capture.ml:2441`), `tc:12556,12910,13043,13597,13714,14314` | copied | restore; marks stdlib-spanned functions only (see 5) |
| `net_dest_params` | function name | `caps:2054` | internal (`scoped_literal_check.ml:41`) | copied | restore |
| `deprecated_fns` | list (scheme, span, message) | `tc:10437` | internal (`tc:3190-3193`, by `==` on the scheme) | copied; must be in the same Marshal value as `vars` | restore |
| `stdlib_internal_actors` | bare type name | `tc:9807-9808` | internal (`tc:2076,5122-5124`) | shared (only stdlib-spanned actors write it) | restore |
| `stdlib_internal_fns` | qualified name | `tc:10450,10459` | internal (`tc:3165-3166,3727-3732,11017`, by `==` on the scheme) | shared; same-value serialization as `vars` | restore |
| `ceiling_extra_roots` | bare let name of the entry module | `caps:1525` | internal (`tc:14435`) | reset: they are the entry module's roots and a dependent has another entry | recompute |
| `fn_scopes` | mangled impl key | `caps:1584,1614` | `Cap_rows.ref_prefix`; `capture.ml:577,581,2167`; `bin/topology_gen.ml:128`; `bin/main.ml:6065,8369` | copied | restore |
| `fn_refs` | function name | `caps:1213,1463,1809,1827` | edges of the fixpoint; `bin/topology_gen.ml:129`; the accessors listed under `own_cap_closures` | copied (merged per key) | restore |
| `fn_row_bodies` | function name to body ASTs | `caps:1227` | `tc:11682,12506,12535`; capture (`capture.ml:613,2457-2468`); role solve | copied (already the rule) | restore; it holds every function body, so it dominates the layer's size |
| `role_grants` | (protocol, role) | `tc:8829` | `tc:13893-13922`; `role_capability_closures` to `bin/main.ml:6065` | copied | restore |
| `fn_grant_points` | function name | `caps:1704` | none: write-only | reset | nothing |
| `scoped_params` | function name | `caps:1686` | `tc:15459`; `capture.ml:2455` | copied | restore |
| `fn_bound_points` | function name, `<fn>$restrict@<line>:<col>`, or `<pkg>$grant` | `caps:910,932,1335`; `tc:12647` | `tc:11619,11701,11727,11827`; `capture.ml:621,641` | copied | restore, minus the `$grant` points (recomputed by `check_dep_grants`); the `$restrict@line:col` keys embed a position |
| `restrict_owners` | `<fn>$restrict@<line>:<col>` | `caps:1334` | internal (`tc:11616`) | copied | restore |
| `grant_owners` | `<pkg>$grant`; values are records with mutable fields | `caps:1535`; `tc:12641-12645` | internal | reset per build (grants are re-derived from the manifest) | recompute |
| `grant_module_pkgs` | module key prefix | `caps:800` | `tc:12488`; `capture.ml:628-636` | copied | invalidate with the grants digest |
| `module_scopes` | module key prefix; `""` for the entry module | `caps:819` (appends) | `Cap_rows.resolve_ref ~mods` everywhere | copied; the `""` key must be dropped from a layer | restore |
| `edge_module_roots` | module key prefix | `caps:805` | internal (`tc:13126`) | copied | invalidate with the grants digest |
| `offer_conts` | physical `session_ty ref` | `tc:4220` | internal, same body (`tc:6983`) | reset | nothing |

Counts: restore 27, recompute 2, invalidate 2, nothing 17.

### 4.3 `Typecheck.env`: the 46 immutable fields

These travel as the env value itself. They were classified from their types and doc comments; their consumers
were not traced field by field, and whether a final env returns each "context" field to its top-level value was
not determined (seed adoption does not reset them).

| group | fields | replay |
|---|---|---|
| declaration tables a dependent reads (23) | `vars`, `types`, `ctors`, `records`, `ty_aliases`, `interfaces`, `sigs`, `protocols`, `impls`, `module_need_scopes`, `module_caps`, `fn_arities`, `qual_fn_arities`, `param_call_arities`, `qual_fn_names`, `fn_aliases`, `proof_caps`, `always_linear_types`, `no_panic_modules`, `cap_dicts`, `local_mods`, `json_derive_sites`, `record_names_snapshot` | restore |
| top-level name maps (5) | `binder_spans` (**span values**), `lambda_arities` (span values), `plain_let_names`, `local_fns`, `gated_shadowed` | restore |
| position context of the walk (18) | `in_logical_predicate`, `in_proof_hints`, `level`, `lin`, `mod_needs`, `mod_need_scopes`, `need_scope_stack`, `current_module`, `cur_fn_public`, `cap_qual_prefix`, `own_records`, `enclosing_package`, `no_panic_mod`, `trusted_linear_body`, `pure_mod`, `no_extern_mod`, `deterministic_mod`, `offer_labels` | nothing (set by the check on top) |

Immutable fields whose values hold mutable cells: `vars` (types with `TVar of tvar ref` and `TChan of session_ty
ref`; a `Mono` scheme with an unsolved cell can be linked by a later check), `impls` (head types and bounds share
variables), `lin` (entries hold refs), `offer_labels` (shares `session_ty ref` with `offer_conts`), `protocols`.
`fn_arities`, `qual_fn_arities`, `param_call_arities`, `binder_spans`, `lambda_arities` carry spans as values.

Counts: restore 28, nothing 18.

### 4.4 Module-level mutable state in `lib/typecheck/` (65 cells)

`core` = `check_module_core`. Kinds: config (set by the driver), scratch, memo, result, hook.

| cell | file:line | kind | producer | reset point | consumers | span-keyed | replay |
|---|---|---|---|---|---|---|---|
| `lint_bare_callbacks` | `capture.ml:37` | config | `bin/main.ml:3108`; `lsp/lib/analysis.ml:2655-2658` | LSP restores; driver never | `capture.ml:2875,2880` | no | invalidate |
| `cache` | `capture_fix.ml:10` | memo | `capture_fix.ml:24` | `capture_fix.ml:14`, per `Capture.analyse` | same file | no | nothing |
| `suppress_whole_record_use` | `typecheck.ml:223` | scratch | `:228-230` | restored `:230` | `:3696` | no | nothing |
| `deferred_pending` | `typecheck.ml:630` | scratch | `:666-669` | restored | `:645` | no | nothing |
| `wildcard_sink` | `typecheck.ml:700` | scratch | `:705-708`, `:891` | restored | `:891` | no | nothing |
| `untyped_reply_handlers` | `typecheck.ml:1579` | scratch | `:9188`, `:1688` | core `:14834`, `:15189` | `:1681` | yes | nothing |
| `untyped_form_actors` | `typecheck.ml:1596` | scratch (end-of-check accumulator) | `:10030` | core `:14837-14839`, `:15191` | `:9217` | no | nothing; a dependent never sees a layer's actors, as today |
| `untyped_form_calls` | `typecheck.ml:1600` | scratch | `:1614` | core `:14838-14840`, `:15192` | `:9310` | AST spans | nothing |
| `variant_ctor_order` | `typecheck.ml:1604` | **result**, never cleared | `:9723` | never | `:9260` (reads entries left by earlier checks) | no | restore; today cold has the stdlib's entries and a cache hit has none |
| `pending_suggest_need` | `typecheck.ml:1945` | scratch | `:1950-1952` | restored | `:1956` | no | nothing |
| `cap_module_let_names` | `typecheck.ml:2824` | scratch | `:9674` | core `:14857` | `:2881` | no | nothing |
| `cap_fn_leaves` | `typecheck.ml:2829` | scratch (cross-function accumulator) | `:7870,7874` | core `:14856` | `:2912` | yes | nothing; a function absent from it is judged not quiet (`:2918`) |
| `cap_discard_sites` | `typecheck.ml:2843` | scratch | `:2895` | `:2944`, core `:14859` | `:2943` | yes | nothing |
| `cap_block_tail_leaves` | `typecheck.ml:2848` | scratch | `:6738` | core `:14858` | `:2854` | yes | nothing |
| `stdlib_only_call_spans` | `typecheck.ml:3225` | scratch | `:3685` | core `:14852`; `with_env` `:15748` | `:3273` | yes | nothing |
| `field_access_keys` | `typecheck.ml:3247` | scratch | `:5399` | core `:14853` | `:4712` | yes | nothing |
| `field_call_arities` | `typecheck.ml:3248` | scratch | `:4713` | core `:14854` | `:14798` | no | nothing |
| `field_fn_values` | `typecheck.ml:3249` | scratch | `:3378` | core `:14855` | `:14830` | spans in payload | nothing |
| `vault_type_map` | `typecheck.ml:3330` | memo (identity guard) | `:3337` | never | `:3335` | holds the type map | recompute (`set_vault_type_map`) |
| `dump_role_authority` | `typecheck.ml:12327` | config | `bin/main.ml:4715` | never | `:14059`, prints the report during the check | no | invalidate: with the flag on, the report is output of the check itself |
| `last_role_solve` | `typecheck.ml:13845` | memo, keyed by physical identity of five env tables | `:13925` | overwritten | `:13853`, reached from `bin/main.ml:6065` | no | nothing; an unmarshalled env always misses and re-solves |
| `last_nonexhaustive_match_spans` | `typecheck.ml:14785` | **result** | core `:15323` | overwritten per core | `lib/refinecheck/refine_reflect.ml:2436`; `bin/main.ml:1047` | yes | recompute from `env.nonexhaustive_match_spans` |
| `capture_escape_hook` | `typecheck.ml:14788` | hook | `:15713` | never | core `:15324` | no | nothing |
| `last_with_env_final` | `typecheck.ml:15738` | scratch | `:15951` | overwritten | `:15968` | no | nothing |
| `stdlib_source_files` | `typecheck_builtins.ml:73` | config | `bin/main.ml:3432,4694,4702,8158,8168,8538`; `typecheck_builtins.ml:310`; `lib/repl/repl.ml:490-493` | driver overwrites | `file_is_stdlib` / `span_is_stdlib`: `lib/tir/lower.ml` (10 sites), `lib/tir/hot_reload.ml:105`, `lib/driver/cap_static.ml:306,342,488`, `lib/desugar/desugar_actor_names.ml:51,86`, `lib/refinecheck` (11 sites), `bin/main.ml` (7 sites) | no | invalidate |
| `cap_strict_ceiling` | `typecheck_builtins.ml:84` | config | `bin/main.ml:3433,4712,8159` | never | `typecheck.ml:15250` | no | invalidate |
| `stdlib_roots` | `typecheck_builtins.ml:102` | config | `bin/toolchain.ml:658`; `lsp/lib/analysis.ml:73` | never | `typecheck_builtins.ml:123,154,186`; `lib/driver/cap_static.ml:504`; `lib/refinecheck/refine_encode.ml:2592` | no | invalidate |
| `stdlib_realpath` | `typecheck_builtins.ml:107` | hook | `bin/toolchain.ml:656`; `lsp/lib/analysis.ml:71` | never | `:109` | no | nothing |
| `under_root_memo` | `typecheck_builtins.ml:120` | memo | `:142` | never | `:127` | no | nothing |
| `stdlib_test_memo` | `typecheck_builtins.ml:183` | memo | `:216` | never | `:190` | no | nothing |
| `base_type_short_names` | `typecheck_builtins.ml:2449` | hook (init once) | `:2450-2458` | never | `:2460` | no | nothing |
| `offer_catchall_depth` | `typecheck_env.ml:1038` | scratch | `typecheck.ml:6585-6586` | restored | `typecheck_env.ml:1049` | no | nothing |
| `vault_pin_frames` | `typecheck_env.ml:1167` | scratch | `:1183` | restored `:1214` | `:1171` | no | nothing |
| `test_build` | `typecheck_env.ml:1226` | config | `bin/main.ml:3229,9159` | never | `typecheck.ml:5614`; `cap_dict_resolve.ml:30`; `lib/jit/repl_jit.ml:624` | no | invalidate |
| `builtin_type_keys` | `typecheck_env.ml:1255` | hook | `typecheck_builtins.ml:2377-2379` | never | `typecheck_env.ml:1276` | no | nothing |
| `ctor_index_cache` | `typecheck_env.ml:1610` | memo, keyed by identity of `env.ctors` | `:1653` | LRU | `:1643` | no | nothing |
| `ctor_index_pending` | `typecheck_env.ml:1612` | memo | `:1649,1651` | `:1651` | `:1646` | no | nothing |
| `registry_fn_scheme` | `typecheck_env.ml:1788` | hook | `typecheck.ml:11458` | never | `typecheck_env.ml:1842` | no | nothing |
| `stdlib_only` | `typecheck_env.ml:2564` | config (static table in a ref, no writer) | initialiser | never | `typecheck.ml:3684,3710,3776`; `typecheck_env.ml:2583` | no | invalidate (covered by the compiler digest) |
| `send_roots_for_tests` | `typecheck_exhaustive.ml:872` | config (test knob, no writer in `lib`, `bin`, `lsp`, `forge`) | none | never | `:910` | no | nothing |
| `proof_based_panic_surface` | `typecheck_modcaps.ml:122` | config | `bin/main.ml:3428,4722,8164` | never | `typecheck_modcaps.ml:224` | no | invalidate |
| `Typecheck_nominal.refs` | `typecheck_nominal.ml:67` | **result** | `compute` `:362,494` | `reset` `:124`, from core `:14879` only | in-check identity lookups; **`lib/tir/lower_types.ml:81,104,112`** | yes | recompute |
| `Typecheck_nominal.user_reserved_refs` | `typecheck_nominal.ml:72` | **result** | `:498` | `:128` | `typecheck_caps.ml` (2 sites); **`lib/tir/lower_types.ml:104,112`** | yes | recompute |
| `Typecheck_nominal.current_entry` | `typecheck_nominal.ml:75` | result | `:342` | `:129` | `:232-248`; `typecheck_caps.ml:2812` (the value recorded into `Json_dispatch`) | no | recompute |
| `Typecheck_nominal.arity_tbl` | `typecheck_nominal.ml:78` | result | `:363` | `:130` | in-typechecker only | no | recompute |
| `Typecheck_nominal.short_tbl` | `typecheck_nominal.ml:83` | **result**, additive, never reset | `:350,364` | never | **`lib/tir/lower_types.ml:171`**; `typecheck.ml` (1 site) | no | recompute |
| `Typecheck_nominal.display_short` | `typecheck_nominal.ml:89` | **result** | `:368` | `:131` | `pp_ty` everywhere after the check; `refine_name` in `lib/refinecheck` (`refine_term.ml:1572`, `refine_encode.ml:2381,2382,2403,2471`, `refine_check.ml:5390`, `refine_reflect.ml:1827`, `overflow_safety.ml:58`) | no | recompute |
| `Typecheck_nominal.qualified_display` | `typecheck_nominal.ml:92` | scratch | `:163` | restored | `:137-143`; `typecheck_unify.ml:408` | no | nothing |
| `Typecheck_nominal.base_shadow_tbl` | `typecheck_nominal.ml:99` | result | `:366` | `:127` | in-typechecker only | no | recompute |
| `Typecheck_nominal.record_refs` | `typecheck_nominal.ml:111` | result | `:500` | `:125` | `typecheck_unify.ml` (2 sites) | yes | recompute |
| `Typecheck_nominal.record_short` | `typecheck_nominal.ml:115` | **result** | `:349` | `:126` | `pp_ty`; `refine_name` (the `lib/refinecheck` sites above) | no | recompute |
| `src_cache` | `typecheck_retire.ml:38` | memo (file lines) | `:51` | never | `:41` | no | nothing |
| `source_cache` | `typecheck_suggest.ml:442` | memo (file text) | `:449` | never | `:445` | no | nothing |
| `_counter` | `typecheck_types.ml:164` | **result** (id source) | `fresh_id` `:165` | never | every later `fresh_var`; `bin/main.ml:407,454` | no | restore (done today, `bin/main.ml:403-408`) |
| `_tvar_names` | `typecheck_types.ml:214` | scratch (display letters) | `:227` | `:241`, from core `:14886`, `capture.ml:2558,2646`, `lsp/lib/analysis.ml:2486` | `:218` | no | nothing |
| `_tvar_ctr` | `typecheck_types.ml:215` | scratch | `:222` | `:242` | `:221` | no | nothing |
| `_record_names` | `typecheck_types.ml:261` | **result** (display) | `register_record_name` `:297,309,311` | `record_names_load` `:276`, from core `:14891` and `with_env` `:15741` | `pp_ty`; `bin/shell_render_gen.ml:212`; `bin/main.ml:451` | no | restore (done twice today: `bin/main.ml:409` and core `:14891` from `env.record_names_snapshot`) |
| `cap_fix_source` | `typecheck_unify.ml:290` | memo | `:304` | never | `:293` | no | nothing |
| `cap_result_rhs` | `typecheck_unify.ml:370` | scratch in intent, never cleared | `typecheck.ml:6778` | never | `typecheck_unify.ml:376` | yes | nothing; no consumer that can look up a layer's block-local binder was found |
| `expand_record_ref` | `typecheck_unify.ml:789` | hook | `:1683` | never | `:793` | no | nothing |
| `expanding_records` | `typecheck_unify.ml:1164` | scratch | `:1434,1620,1662` | restored | `:1413,1617,1655` | no | nothing |
| `record_home_defs` | `typecheck_unify.ml:1174` | scratch; holds a whole env | `:1428` | core `:14878` | `:1612-1615` | no | nothing |
| `expanding_aliases` | `typecheck_unify.ml:1185` | scratch | `:1331` | restored | `:1308,1316` | no | nothing |
| `module_locality` memo | `typecheck_env.ml:2210-2211` | memo | `:2221` | never | `:2216` | no | nothing |
| `placeholder` counter | `typecheck_suggest.ml:128-129` | scratch (negative id source) | `:130` | never | `:346` | no | nothing |

Counts: restore 3, recompute 11, invalidate 8, nothing 43.

### 4.5 State outside `lib/typecheck/` that typechecking fills, or that a layer changes

`lib/typecheck/dune` links only `march_ast march_errors march_modules march_caps march_desugar`, so these are the
only libraries the typechecker can write into. Every `March_*.` reference in `lib/typecheck/*.ml` was followed.

| cell | file:line | written by | reset point | consumers | span-keyed | replay |
|---|---|---|---|---|---|---|
| `Json_dispatch.tbl` | `lib/ast/json_dispatch.ml:34` | the end-of-check sweeps: `typecheck_caps.ml:2811`, `:3165` | `Json_dispatch.reset ()` at `typecheck.ml:14848`, the start of every `check_module_core`, seeded or not; not by `check_module_with_env` | `lib/tir/lower_expr.ml:1166-1167,1214`; `lib/eval/eval.ml:2484,2488,2503,2597` | **yes** | recompute, by re-sweeping the restored site lists |
| `Json_dispatch.schemas` | `lib/ast/json_dispatch.ml:43` | `typecheck_caps.ml:3166` | same | `node_send_rewrite` (`lower_expr.ml:1166`, `eval.ml:2488`); `eval.ml:2523` | **yes** | recompute |
| `Vault_dispatch.stamp` | `lib/ast/vault_dispatch.ml:15` | `set_vault_type_map` `typecheck.ml:3338`, from `infer_expr` `:3681`, core `:15327`, `with_env` `:15959` | never; re-pointed when a different `type_map` is seen | `lib/tir/lower_expr.ml:1150-1151`; `lib/eval/eval.ml:2456-2457` | closure over span-keyed tables | recompute: something must call `set_vault_type_map`, which is not in `typecheck.mli` |
| `Session_term.typecheck_views` | `lib/ast/session_term.ml:116` | `typecheck_session.ml:353,356`, from the `DProtocol` arm `typecheck.ml:10650` | never | `bin/session_validate.ml:101,121` (from `bin/main.ml:3455,4778`, `bin/guarantees.ml:456,460`) | no | restore; only the entry file's protocols are queried today |
| `Protocol_states.protocols` | `lib/ast/protocol_states.ml:88` | `typecheck.ml:10651`; also desugar `desugar_endpoints.ml:2627` | never | typechecker diagnostics only | no | nothing while desugar still runs |
| `Dep_grants.proven` | `lib/caps/dep_grants.ml:247` | `check_dep_grants` `typecheck.ml:13079` (called at `:15239`) | only `Dep_grants.set_active` (`dep_grants.ml:292`) | `lib/tir/lower_state.ml:287` to `lib/tir/auth_rt.ml:1032,1051` | no | recompute, from restored `fn_row_bodies` and `grant_module_pkgs` |
| `Dep_grants.edge_proven` | `lib/caps/dep_grants.ml:233` | `typecheck.ml:13362` | `set_active` (`:293`) | `lib/tir/auth_rt.ml:1239` | no | recompute |
| `Dep_grants.membership`, `conflict_tbl` | `lib/caps/dep_grants.ml:246,260` | memo of `package_of_file` | `set_active` | `lower_state.ml:278`; `eval.ml:4278,4325,4370`; `resolver.ml:682` | no | nothing (self-filling); whether a conflict could go unreported because only a skipped check would have asked is undetermined |
| `Dep_grants.owner_memo`, `owner_conflict_tbl` | `lib/caps/dep_grants.ml:234,243` | memo of `owner_of_file` | `set_active` | `lower_state.ml:263`; `eval.ml:711,735,4336`; `resolver.ml:685` | no | nothing |
| `Dep_grants.lib_entries` | `lib/caps/dep_grants.ml:251` | memo | `set_active` | same readers | no | nothing |
| `Module_registry.registry`, `loading` | `lib/modules/module_registry.ml:33,36` | `ensure_loaded`, from `typecheck_env.ml:1935-2059`, `typecheck.ml:3818,6191,15310` | no caller of `reset` | every outside reader calls `ensure_loaded` itself | no | nothing; the content of registry-loaded stdlib files belongs in the key (whether today's stdlib cache key covers them is undetermined) |
| `Module_registry._stdlib_index` | `lib/modules/module_registry.ml:48` | `find_stdlib_file` | none | `lower.ml:562`, `lower_decls.ml:593`, `resolver.ml:93,295,713`, `bin/main.ml:7785,8804` | no | nothing |
| `Cap_rows.bodies_classified` | `lib/caps/cap_rows.ml:221` | `seed_of_bodies` | never | none (a counter a test pins) | no | nothing |
| `Test_report.display_file` | `lib/errors/test_report.ml:56` | once at module initialisation, `typecheck_builtins.ml:171` | n/a | report rendering | no | nothing |
| `Refine_msg.table`, `purged` | `lib/ast/refine_msg.ml:24,27` | **desugar**, not typecheck: `desugar.ml:1044`; reset per `desugar_module` (`desugar.ml:2642`) | `begin_pass`, `purge_file` | `lib/refinecheck/refine_call.ml:55,4149` | **yes** (predicate conjunct spans, independent of typing) | restore, with a desugared-AST cache (as `bin/toolchain.ml:713,729` does); a layer that only skips typecheck needs nothing |
| `Desugar._synth_counter` | `lib/desugar/desugar.ml:51` | every `fresh_arg_name`; never reset; advanced also by the typechecker's registry lazy loads | never | it is the `start_line` of every `__synth__` span, which is a `type_map` key (`desugar.ml:60-64`, `lower_decls.ml:419`) | **it makes span keys** | invalidate, or make it deterministic first (see 5) |
| `Desugar_derive._salt_seen`, `_synthetic_span_counter`, `_synthetic_span_salt` | `lib/desugar/desugar_derive.ml:101-104` | per derived declaration | `reset_salt_counts` `desugar.ml:2641` | derive-generated spans | makes span keys, deterministic per module | nothing |
| desugar scratch (`expr_err_ctx`, `own_check_module`, `alias_table`, `csrf_conn_in_scope`) | `lib/desugar/desugar.ml:451,1070,821-822,351` | saved and restored inside `desugar_module` | restored | desugar only | no | nothing |
| `Protocol_states.table`, `calls`; `Desugar_endpoints.step_spans`, `emitted` | `lib/ast/protocol_states.ml:43,51`; `lib/desugar/desugar_endpoints.ml:163,2504` | desugar | never | typechecker diagnostics (`typecheck_unify.ml:133,147`, `typecheck.ml:4925,4930,5038`); `--emit-protocols` | no | nothing while desugar still runs |
| the diagnostics of the layer's own check | returned list | every warning and hint of the package | n/a | printed by the driver; `forge build` shows dependency warnings | spans in payload | restore and re-emit on a hit |

Counts: restore 3, recompute 5, invalidate 1, nothing 11.

Cells the typechecker reads but does not write (`Errors.parse_error_extra`, `Errors.use_color`,
`Errors.explain_hints_shown`, `Dep_grants.active_*`, `Module_registry._stdlib_dir`, the `Desugar_endpoints`
option cells, `Desugar_actor_names.is_stdlib_file`, the `Resolver` memos) need nothing from a layer;
`march_typecheck` does not link `march_resolver`.

A driver-side closure over the type map, for completeness: `Eval.ctor_type_of_span`, installed at
`bin/main.ml:7937-7942` and read at `lib/eval/eval.ml:381`.

### 4.6 Consumers of the span-keyed type map

Every reader keys by `Ast.span`. An absent span yields `Lower_types.unknown_ty` in lowering, not an error.

- Driver: `bin/main.ml:4738` (binding), `:4769` and `:3265-3282` (refinement, `Overflow_safety`), `:4783`, `:3460`
  (termination report), `:4802,4810,3470,3478` (reflect and law reports), `:4941`, `:8328` (`Cap_static` input,
  `lib/driver/cap_static.ml:267,597`), `:5017,5065,8306,8312` (`Contract_pipeline`, `lib/tir/contract_pipeline.ml:481-490,543-558`),
  `:5132` (`bin/emit_core_ast.ml:31`), `:5156` (`bin/shell_cmd.ml:516,564`), `:5322` (`Lower.lower_module`, the main
  consumer), `:7735` (JIT stdlib precompile), `:7937-7942` (the eval hook), `:3434-3503` (`march test`),
  `:8181-8328` (`march check`).
- Lowering, through `Lower_state.ty_of_span` (`lower_state.ml:853-860`), `ty_of_expr`, `is_call_request`,
  `resolve_iface_method` (`:1463-1496`): `lower_decls.ml:419,424,447-451,574`; `lower.ml:640,1230,1429`;
  `lower_actor.ml:457`; `lower_expr.ml` (about 45 sites, `:46` to `:1799`); `lower_match.ml` (17 sites, `:72` to
  `:1160`); `lower_state.ml:351,1221`.
- Refinement, through `Refine_encode.call_type_map` (`refine_encode.ml:2360`, set at `refine_check.ml:10427`):
  `refine_check.ml:390,423,3076,4700,5409`; `refine_encode.ml:2414,2487,2512,2518`; `refine_param.ml:527`;
  `refine_term.ml:813,1567,1860`; `overflow_safety.ml:48-54`; `refine_reflect.ml:481,2468`; `refine_infer.ml:208,406`.
- Inside the typechecker after inference: `capture.ml:347`, the Vault stamp `typecheck.ml:3341`, `Ghost.check`
  `typecheck.ml:15315`.
- JIT and REPL: `lib/jit/repl_jit.ml:1383,1463,1604,1757,2603,2146-2147,2410-2427,2617-2620`;
  `lib/repl/repl.ml:277-296,342-345,505-533`.
- Other: `lib/driver/js_pipeline.ml:19,50`; `lib/lint/lint.ml:431,510`; `lib/search/search.ml:257`.
- LSP: `lsp/lib/analysis.ml:1235,2654,2839,2918,3325,3449,3645,3732,3916,4699,5066`;
  `lsp/lib/code_actions_ast.ml:108,248,274,643,752`; `lsp/lib/code_actions_diag.ml:411,811`;
  `lsp/lib/typecheck_cache.ml:54`.

`inst_witnesses` and `scheme_witnesses` have no reader in `lib/tir`, `lib/refinecheck`, `lib/eval` or `lib/jit`;
outside the typechecker only `bin/emit_core_ast.ml:50,77` and the LSP copy read them.

### 4.7 Span-keyed entries, in one list

A line inserted above a declaration shifts every one of these for that file. For a layer of a package whose
sources did not change this is harmless; it matters for any finer grain than "whole package", and for the stdlib
env cache whenever a stdlib file changes.

`type_map`, `vault_calls`, `inst_witnesses`, `linear_generic_uses`, `nonexhaustive_match_spans`,
`node_send_sites`, `json_cap_sites`, `mint_cap_sites`, `cap_impl_sites`, `cap_dict_sites`, `cap_dict_decl_sites`,
`deferred_check4`, `deferred_unused_needs`, `import_tracker`, the spawn keys of `decl_sites`, the
`$restrict@<line>:<col>` keys of `fn_bound_points` and `restrict_owners`, the span values in `fn_arities`,
`qual_fn_arities`, `param_call_arities`, `binder_spans`, `lambda_arities`, `deprecated_fns`, `role_grants`,
`fn_bound_points`; `Json_dispatch.tbl` and `schemas`; the `Vault_dispatch.stamp` closure;
`Typecheck_nominal.refs`, `user_reserved_refs`, `record_refs`; `last_nonexhaustive_match_spans`; `Refine_msg`;
and the per-check scratch cells marked "yes" in 4.4. `stdlib_fns` is name-keyed but is populated by a span test
(`span_is_stdlib`).

### 4.8 End-of-check sweeps that walk a seed's entries

None of the list sweeps clears its list; only `check_deferred_imports` does.

| sweep (`typecheck.ml`) | walks the seed's entries | effect on a non-stdlib layer |
|---|---|---|
| `check_mint_cap_sites` `:15187` | yes | time; a seed site that failed is reported again |
| `check_linear_instantiations` `:15188` | yes, every polymorphic use site in the seed | the largest wasted sweep; reads `linear_ok_ids` |
| `check_cap_dict_decls` `:15193`, `check_cap_impl_sites` `:15194` | yes | time |
| `check_json_cap_sites` `:15195`, `check_node_send_sites` `:15196` | yes | **load-bearing**: after `Json_dispatch.reset ()` this is what restores the dispatch target of every seed site |
| `check_module_needs` `:15217` | merges into seed keys, can delete a seed key a user function shadows (`typecheck_caps.ml:1157-1163`) | mutates the layer; entry-level keys of layer and dependent share one namespace |
| `fn_capability_rows_tbl`, `check_main_grant` `:15232-15234` | fixpoint over everything (required) | a bare `main` key left in a layer is taken for this program's `main` (the case `lsp/lib/typecheck_cache.ml:63-69` describes) |
| `check_fn_bounds`, `check_restrict_reach` `:15235-15236` | every bound point, no span filter | required (a new impl can widen a seed bound point's row); a layer-only violation is re-reported in every dependent |
| `check_dep_grants` `:15239` | reads all `fn_refs` keys; writes `fn_bound_points`, `grant_owners` | the `$grant` entries it writes would be persisted into a layer |
| `check_role_grants` `:15243` | all `role_grants` | a layer protocol's `role R needs` is compared with the dependent's `main` grant |
| `check_stdlib_mediated_ceiling` `:15250-15276` | every `fn_refs` key not in `stdlib_fns` is a "user function" | every function of a non-stdlib layer is held against its module's `needs` again in each dependent; `has_main` flips if any layer key is `main` or ends `.main` |
| `check_no_panic_module` `:15278-15288` | all `nonexhaustive_match_spans`, filtered by containment | time |
| `warn_unused_imports` `:15293` | only if the seed still has its `import_tracker` | none for a Marshal'd seed |
| `Capture.analyse` `:15324` | every `fn_row_bodies` key not in `stdlib_fns` | every body of a non-stdlib layer is re-analysed, and can be re-reported, in each dependent |

Whether `Err` drops an identical diagnostic reported twice was not determined.

### 4.9 Environment reads

The two the incremental plan names, and their current anchors:

| read | anchor today | plan's anchor | when |
|---|---|---|---|
| `MARCH_CAPTURE_FAULT` into `capture_fault_for_test` | `lib/typecheck/typecheck.ml:15392` | `typecheck.ml:13719` (drifted) | module initialisation |
| `MARCH_CAPTURE_DEBUG` into `debug` | `lib/typecheck/capture.ml:29` | `capture.ml:29` (still exact) | module initialisation |

Other reads at module initialisation: `lib/jit/repl_jit.ml:320`, `bin/static_link.ml:68`, `bin/main.ml:2799`,
`lib/refinecheck/refine_reflect.ml:1383`, `lib/refinecheck/reflect_stage.ml:47`, `bin/shell_cmd.ml:210,335`.

Reads inside the typechecker at call time: `typecheck.ml:13378` (`MARCH_DUMP_DEP_PROVEN`), `:14280`
(`MARCH_DUMP_CAP_ROWS`), `:15684` (`MARCH_CAPTURE_ESCAPE`); `typecheck_reorder.ml:343,454` (`MARCH_DEBUG_ORDER`);
`typecheck_unify.ml:771` (`MARCH_DEBUG_TC`). `lib/tir` has many `lazy (Sys.getenv_opt …)` latches; they were not
listed one by one. The dump variables print during the check, so with one set a layer hit prints nothing: either
key the layer on them or bypass the layer when one is set.

The plan's anchors `bin/main.ml:4712-4722` and `8158-8164` (driver configuration cells set before the check) are
still exact.

## 5. Entries that look hardest for A3

1. **`Json_dispatch` is rebuilt from the env, against the final env.** It is reset by every check and refilled by
   re-sweeping the site lists that ride in the env. The sweep resolves each site against the *dependent's* final
   env: `json_dispatch_head` (`typecheck_caps.ml:2708`) needs a unique record declaration among all records, and
   `qualified_name` (`:2987`) strips the current entry module's name from the wire tag. A layer that stored
   finished entries could disagree with a combined check; a layer that stores the site lists must keep being
   re-swept, in every dependent, forever.
2. **The stdlib "layer" is not closed.** The final stdlib env has 16 `Mono` bindings with an unsolved type
   variable (all `Channel.ChannelSocket.*`) and one `Poly` with a free one (`JsonStream.each_typed`); the whole
   program has 47 (for example `Bastion.JS.add_event_listener`, `Conduit.Auth.*`). A dependent can link those
   cells in place, so a layer's meaning can depend on who used it first. Today a fresh unmarshal per process hides
   this. Two dependents sharing one in-memory layer would not be independent.
3. **Type-variable ids tie a layer to its exact base.** `linear_ok_ids` and `scheme_witnesses` are keyed by ids
   from the process-global `_counter` (67,866 after the stdlib, 121,924 after forgepm; the comment at
   `bin/main.ml` near the restore says about 2,000 and is stale). Sibling layers built in separate processes on
   the same base mint the same id range, so merging two of them would mark unrelated variables as opted in.
   Layers must form a chain, or ids must be renumbered on load.
4. **Physical equality on schemes.** `deprecated_fns` and `stdlib_internal_fns` are matched against `env.vars` by
   `==` (`typecheck.ml:3166,3193,3732`). They hold only if the side table and `vars` come out of one Marshal
   value. A layer stored as a delta and attached to a separately loaded base breaks all three gates silently.
5. **`stdlib_fns` is the only "already checked" marker, and it is a span test.** For a non-stdlib layer,
   `Capture.analyse`, `check_stdlib_mediated_ceiling`, `check_fn_bounds` and `check_role_grants` treat every
   layer function as the dependent's own: re-analysed, re-reported, and a layer key named `main` flips
   `has_main`. A3 needs a second marker ("checked in a layer") and each of those sweeps needs to honour it.
6. **The entry module's keys share a namespace.** Entry-level functions are stored under bare names and
   `module_scopes[""]`; `ceiling_extra_roots` are "the entry module's lets". A layer whose package has an entry
   module leaves those behind for the dependent's entry to inherit, and `check_module_needs` deletes a seed key a
   user function shadows (`typecheck_caps.ml:1157-1163`).
7. **`Typecheck_nominal` is a result that lives outside the env.** Lowering (`lower_types.ml:81,104,112,171`) and
   refinement read it after the check; three tables are span-keyed; it is filled only by `compute` at the top of
   `check_module_core`. It is cheap (0.1% of the run), so recompute over the layer's declarations plus the
   dependent's; but that means the layer's desugared declarations must be available on a hit.
8. **`Vault_dispatch.stamp` is a closure, not data.** It captures one `type_map` and one `vault_calls` by
   identity and can only be installed by running the typechecker.
9. **`Dep_grants.proven` and `edge_proven` change the IR, not the diagnostics.** If they are missing after a hit,
   every granted function keeps its runtime frame: sound, slower, and a different CAS key than a miss. No test
   that looks at diagnostics would notice.
10. **`Desugar._synth_counter` makes `type_map` keys that depend on process history.** `__synth__` spans use a
    counter that is never reset and not salted by module; they key the synthesised parameters of multi-clause
    functions, which lowering reads by span. A layer's keys are numbered by the process that built it, and a
    later process can mint the same keys and overwrite them. Found by reading, not reproduced; whether the
    existing stdlib caches already hit it is undetermined.
11. **Diagnostics and reports are side effects of checking.** Dependency warnings (forge prints them), the
    `--dump-role-authority` report and the `MARCH_DUMP_*` output all come from inside the check. A hit must
    replay the stored diagnostics and must not be taken when a report is requested.
12. **Non-clearing sweeps.** `check_linear_instantiations` re-judges every polymorphic use site of the seed in
    every check. Cheap today (the whole sweep group is 0.1%), but it grows with each layer unless
    `linear_generic_uses` is reset.
13. **`variant_ctor_order` is never reset**, so today a cold stdlib check and a cache hit leave different content
    for `check_untyped_call_form` (`typecheck.ml:9260`). Latent; a layer makes it permanent unless stored.
14. **Layer size.** `fn_row_bodies` holds every function body's AST, and the type map has 159,092 entries for the
    stdlib and 289,792 for the whole program. The stdlib blob is 13.9 MB today.

## 6. Where this contradicts the plans

1. **Check is not the longer one.** Compile is, by about 1.1x (median wall) on this build.
2. **A3's saving is overstated, and the cost is elsewhere.** The plan expects a dependency layer to take typecheck
   from about 6.5 s to 2 to 2.5 s. Typecheck time is the per-module capability fixpoint (76 to 81% of
   `check_module_core`), and the app's modules still force it over whole-program tables after a layer. A
   dependency layer removes about 13% of a run. Solving the fixpoint once per check removes 27 to 33% with no
   layer and no new on-disk state, and should come first; it also changes what A3 is worth.
3. **A third of `march check` is repeated `resolve_imports`**, which no package in the plan names.
4. **The env is larger than the plan says**: 94 fields and 48 mutable containers, not about 91 and 44.
5. **The LSP's `derive` handles 45 of the 48 containers**, not 8. It omits `import_idx`, `net_dest_params` and
   `deferred_check4`.
6. **`Refine_msg` is filled by desugar, not by typechecking.** Its keys do not depend on typing. It belongs to a
   desugared-AST cache (which already saves it), not to a typecheck layer.
7. **The stdlib typecheck cache lives in `~/.cache/march`**, has no trim, and is not under `~/.march/cas`, where
   the plan wants stores.
8. **The stdlib env is not a closed layer** (item 2 of section 5), which the plan's "result of typechecking one
   package, stored and reused" assumes.
9. **`typecheck.ml:13719` has drifted to `15392`.** `capture.ml:29` and the two `bin/main.ml` anchors are exact.
10. **Refinement is not uniform between the two invocations.** `march check` skips stdlib bodies; the compile,
    under `--hot-reload`, does not, and spends about the same share (18 to 20%) on it.

## 7. What was not determined

- Whether a final env returns each position-context field (4.3) to its top-level value.
- Whether dep-grant dispatch (`typecheck.ml:12707`) is ever asked about a use site inside a dependency
  (`inst_witnesses`).
- Whether `Err` de-duplicates a diagnostic reported twice.
- Whether the stdlib cache key covers files reached only through `Module_registry`.
- Whether the shipped stdlib has `from_json` or `Node.send` call sites, and whether any registry-loaded stdlib
  module declares an `@[endpoints]` protocol.
- The `_synth_counter` key collision (section 5, item 10) was not reproduced.
- The post-typecheck compile stages were not split into stdlib, dependencies and app.
- The check and the compile were not timed running concurrently, which is how `forge build` runs them.
