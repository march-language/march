# Backend object cache — implementation plan

**Date:** 2026-12-02
**Status:** P0 done (2026-12-02), with a prototype of P2: see
`specs/plans/incremental-codegen-cas-baseline-4.md`. Results in §8 below. P1 is the next step and
waits on go criterion 2 (§6).
**Parent:** `specs/plans/incremental-codegen-cas-plan.md`, Part B (B2–B5). This file turns
B3a / B3-lite / B4 into ordered, reviewable steps, using a source check done on 2026-12-02. Where
the two disagree, this file is newer. Line anchors are from 2026-12-02.

## 1. The problem in one paragraph

Any real edit misses both whole-program cache keys and re-runs the whole back end. For
`examples/topology_app`, a one-line leaf edit at `--opt 2` costs 15.7 s. Of that, `llvm-emit` is
about 3.5 s and `clang` about 8.2 s (baselines 2 and 3). Most of that code is stdlib
specialisations the edit did not touch. `forge build` and `forge test` run at **`--opt 0`** unless
asked for a release build (`forge/lib/cmd_build.ml:144`, `forge/lib/cmd_test.ml:108`), so the
edit loop people actually sit in is `--opt 0`. There the same edit is 8.4 s with 5.0 s of back end.
We have **no measurement of how that 5.0 s splits between emit and clang**. If emission is still
~3.5 s, clang at `-O0` is only ~1.5 s, and caching objects alone would save little in the dev loop.

## 2. The key design change against the parent plan

The parent plan keys a cached object on a **TIR-level** key: `fn_key` per function plus a
`globals_digest` of every program-wide emitter input (§15). The 2026-12-02 source check found
that list is not just stale, it is open-ended. These whole-program decisions change the body or
the emitted code of a **stdlib** function when only **user** code changes:

| Decision | Where | How user code changes stdlib code |
|---|---|---|
| Collision set | `collision_set.ml:27-57` | A user type sharing a short name with a stdlib type makes it "colliding": forced Boxed (`kind.ml:136`), tags from a program-wide counter (`llvm_toplevel.ml:1112-1154`), qualified impl names inside stdlib bodies (`lower.ml:144-170`), `__march_ifdispatch` sentinels (`mono.ml:820-868`) |
| `Single_use_inline` | `single_use_inline.ml:14-17, 181-240` | Inlines a callee only if it has exactly one reference in the whole program. A user call to stdlib helper B stops B being inlined into stdlib A, so A's body changes |
| `Drop.owning_apply_fns` | `drop.ml:991-1060` | Verdict per closure type from every allocation site in the module |
| `Hof_spec` clone budget | `hof_spec.ml:101, 163-167, 236-240` | 16 clones per HOF, handed out in `tm_fns` order; user sites can use up a stdlib HOF's budget |
| `record_to_typename` | `mono.ml:1621-1628` | `Hashtbl.replace`: the last record with a given shape wins, so a user record can take over structural dispatch in stdlib code |
| Extern-forced Boxed | `kind.ml:121-127` | A user extern that mentions a stdlib type makes that type Boxed |
| `Fold.has_user_not` | `fold.ml:49-50` | A user top-level `not` changes constant folding everywhere |

Each is a cache key input a TIR-level key must name, and the next pass someone adds will add
another. The parent plan's guard for that (verify mode, §17) catches it only in CI.

**So the first cache is keyed on the unit's emitted LLVM IR text, not on TIR.** Every build still
runs the whole pipeline and emits every unit. Then, for each unit:

```
obj_key = BLAKE3("obj-v1" ++ unit .ll text ++ Cas.compiler_identity
                 ++ Runtime_archive.cc_identity ++ exact clang flags)
```

A hit skips `clang -c` for that unit. This is sound by construction: the same IR text, compiler
and flags give the same object. Nothing about which program-wide inputs matter has to be known.
All the decisions in the table above can only cause a **miss**, never a stale object. The
classifier that decides which function goes into which unit affects the hit rate, never
correctness.

The cost: it saves clang time, not emit time. Skipping emission needs a TIR-level key, and
that is step P4, which runs only if P0 says emission dominates the dev loop. P4 then has a
built-in oracle: the IR-text key from P2 says whether a TIR-level hit would have produced the
same text.

## 3. Steps

```
P0 measure ──► P1 emitter refactor (N=1 byte-identical) ──► P2 two units + IR-keyed object cache
                                                             │
                                  P3 hit-rate work ◄─────────┘
                                  P4 skip stdlib emission (TIR key, verified by P2's IR key)   [only if P0 says so]
                                  P5 --opt 2: ThinLTO or stay monolithic                        [parent B5]
```

### P0 — Measure (½–1 day, no compiler change)

Needs a machine with the OCaml toolchain (the cloud container used to write this plan has none).

1. Re-run `scripts/compile-time-bench.sh --opt 0 --corpus topology` and record the
   `llvm-emit` and `clang` stamps separately. Add a `--opt 0` row split by stage, in the same
   format as baseline 2's "One topology leaf-edit compile, stamped".
2. Split `clang` into compile and link: run the `MARCH_ECHO_CC` command by hand as `clang -c`
   then a link step.
3. Count the post-opt functions in topology: stdlib-pure vs user-touched (the §4 classifier, run
   offline from `march query origin` / provenance). Also count IR bytes per class in the `.ll`.
4. **The stability test, which decides whether P2 is worth it:** compile topology, make a leaf
   edit, compile again. Split both `.ll` files with the classifier and diff the stdlib part.
   Small diffs that are only renumbering (`@.strN`, SSA names) mean P1's per-unit counters fix
   them. Real body changes name which of the §2 decisions fired.
5. Profile `llvm-emit` once (`perf record` on Linux). It doubled between baselines 1 and 2
   without explanation; #807 found a quadratic scan in the next stage over. A plain speed-up
   here helps every build and needs no cache.

**Exit:** a dated `specs/plans/incremental-codegen-cas-baseline-4.md` with the four numbers
(emit, clang compile, link, stdlib share), and a go or no-go for P2 and P4 written into §6 below.
Rough rule: P2 is worth it if stdlib-unit `clang -c` time is over ~1 s at `--opt 0` or the
`--opt 2` loop matters to someone. P4 is worth it if emission is over half the `--opt 0` back end.

### P1 — Emitter refactor, one unit, byte-identical (2–3 weeks)

This is the parent plan's B3a, with the 2026-12-02 inventory of what is single-module today.
`Llvm_toplevel.emit_module` (`llvm_toplevel.ml:1636-2559`) becomes:

```
Llvm_toplevel.prepass     : args -> tir_module -> prepass            (* no emission *)
Llvm_toplevel.emit_unit   : prepass -> unit_id -> fn_def list -> unit_ir
Llvm_toplevel.emit_shared : prepass -> unit_ir list -> string
```

`unit_ir` carries the unit's text **and** what the finaliser needs from it: atom names used,
`called_syms`, `rec_shape_globals`, fn-table entries, `hr_so_slots`. Today these are read from
global accumulators or from the finished text.

**Prepass (built once, shared read-only by every unit):** `hr_names` slot table, `collision_set`,
`k_table`, `ctor_info` (with tags), externs, every `top_fn_*` table, `zero_arg_fns`,
`unqualified_fns`, mutual-TCO groups, `native_vec_params`. Every unit's ctx is built from the
**whole** prepass. A unit that only registers its own functions builds `$clo_wrap` from use-site
types, which is the documented SIGSEGV / wrong-Float class (`llvm_emit.ml:493-516`).

**Per-unit ctx:** its own `buf`, `preamble`, `extra_fns`, `str_ctr`, dedup tables, ctor
descriptor, and its own debug-info metadata numbering (`dbg_*` are globals today,
`llvm_toplevel.ml:70-74`).

**Shared unit:** `@main`, test-runner main, `@.rpc_impl_*` (whole-program indices), HCR and
`--compile-so` init, capability markers (from the **union** of units' `called_syms`), `@llvm.used`,
the fn-table end bound, `embed_hcr_metadata` and `Shell_ident` globals.

**Program-wide pieces that are single-module today and need a real change:**

| Piece | Today | Change |
|---|---|---|
| Atom show-table | `internal` `@march_atom_to_string`, no registry fallback in the native variant (`llvm_toplevel.ml:828-848`); fills during emission | Each unit registers its own namer table with the runtime (`march_set_atom_namer` already keeps a list), like the `~jit` variant. `Show` looks names up through the runtime |
| Function table | One slot: `march_fn_table_register` overwrites (`march_runtime.c:2470`); `@march_text_end` must be above every entry or the table is silently dropped (`:2482-2489`) | Register one table per unit, each with its own start/end bound (a per-unit end marker function). Runtime keeps a list |
| RC-trace sites | Ids from 0 per module; `march_rc_sites_register` overwrites (`march_runtime.c:206`) | Register with a per-unit base offset, or keep `--rc-trace` monolithic (simplest; it is a debug mode) |
| Closure / record drop registration | Built from `m.tm_fns` and the ctx's `rec_shape_globals` in main's module (`llvm_toplevel.ml:945-995`) | One registration per unit via `@llvm.global_ctors`; runtime already accumulates (`march_clo_register_drops`) and interns (`march_record_register_drops`) |
| Cap markers | External `constant i8 1` from global `called_syms` | Shared unit only, from the union. A cached unit's `called_syms` is stored in its `.meta` |
| Debug info | Global counters, one `!llvm.dbg.cu` | Per-unit block and `attach_call_dbg` pass |
| Actor aliases `__migrate_*`, `__on_stop_*` | Appended next to the aliasee | Unchanged rule: alias goes in the aliasee's unit |

**Guard:** with one unit, `scripts/ir-oracle.sh` shows zero diff over its ~240 programs. Prove
it red first with a one-character change in the emitter. Full suite green. The refactor changes
no output, so it can merge on its own and protects itself against the emitter growing further
(1 809 → 2 559 lines since October).

**Split P1 into reviewable PRs:** (a) prepass record extracted, emission unchanged; (b) finaliser
inputs collected into `unit_ir` instead of globals and text scans; (c) runtime registries made
multi-unit (atom namer lookup, fn-table list, drop registration per unit), each with a C-level
test; (d) `emit_shared` split out. Each PR is byte-identical at N=1.

### P2 — Two units and the IR-keyed object cache (1–1½ weeks)

**Partition (the classifier).** A post-opt function goes into the **stdlib** unit only if:
- its own provenance span is under the stdlib root (`Typecheck_builtins.span_is_stdlib`), and
- every `host` in its chain is stdlib, and
- its `derived` chain names no user material: no user type in a `Mono_of` type list, no user
  apply in `Hof_spec_of`, no user host behind a `Defun_of` / `Clone_of`, and
- it is not a Perceus owned clone (`perceus_core.ml:1243-1254`; its existence depends on call
  sites).

Everything else, including functions with no provenance (`$drop$…` glue from Drop,
`drop.ml:1772, 1807`), goes into the **user** unit. User types are recognised by their
declaration module. `tm_types` carries no origin today, so lowering records one (a small side
table next to provenance). A wrong answer here costs hit rate only.

Inside the stdlib unit, functions are emitted in **sorted symbol order**, not `tm_fns` order, so
an unrelated edit that reorders `tm_fns` does not change the text.

**Linking rules for N=2:**
- On-demand helpers (`$clo_wrap`, `__march_eq_*`, `__march_ifdispatch$*`) are external today
  and would be duplicate symbols. Under N>1 they become `linkonce_odr`, the rule the REPL already
  uses (`Llvm_ctx.session_helper_linkage`, `llvm_ctx.ml:1221-1237`). Every unit is emitted
  from the same prepass in the same run, so two copies are identical by construction. That is
  the condition `linkonce_odr` needs, and it is why emitting every unit fresh matters.
- Cross-unit `declare`s use the real `k_table` (`llvm_param_ty ~k_table`). The REPL's
  `fn_declare_str` uses `Kind.empty` (`llvm_toplevel.ml:655-671`), which is only right because
  the REPL never unboxes. Reusing it here would be an ABI break with no link error.
- Mutual-TCO groups and SCCs stay inside one unit.

**Object store:** `<project>/.march/cas/objects-v1/<aa>/<rest>.o`, with write-through to
`~/.march/cas/objects-v1/` (the global tier lets the stdlib object be shared across projects).
Temp file + `Unix.rename`, as `Cas.copy_file_exec` does. A `.meta` sidecar holds unit id, member
symbols, the unit's `called_syms` and atom names. Compile misses in parallel (`clang -c` per
unit), then one link command with today's input order: runtime objects, shared, stdlib, user,
user FFI, `ffi_link`.

**Switch:** `--codegen-units=2` / `MARCH_CODEGEN_UNITS=2`. Default stays 1. Eligible only where
`Runtime_archive` is eligible: native target, not WASM/JS, not `--compile-so`, not hot reload,
not `--rc-trace`, not shell builds. `MARCH_NO_RUNTIME_CACHE=1` also turns the object store off.
`MARCH_DEBUG_UNITS=1` prints unit id, key, hit/miss, member count. `march query key --unit`
(parent §12) reads the `.meta`.

**Guards (all in CI before the switch is offered to users):**
- N=1 vs N=2: same program output and exit code on the `test_oracle` corpus and `bench/` at
  `--opt 0`.
- Link every `bench/*.march` and `test/native` fixture at N=2 (duplicate or undefined symbols).
- Per-unit `llvm-as` over `test/native`.
- Behaviour tests for the silent cases: a compiled panic in each unit still names its March
  function (fn table); `show(:atom)` where the atom is created in user code and shown from a
  stdlib function, and the reverse (atom table); a leak-delta test with closures and records
  allocated in both units (drop registration).
- The suite's native rules once with `MARCH_CODEGEN_UNITS=2`.

### P3 — Hit-rate work (as needed, each its own todo)

Measured with an edit-sequence test (parent §17's `test/test_incremental.ml`, Slow): random leaf
edits to topology and two `bench/` programs; record whether the stdlib object hit. Expected
fixes, in the order P0's diff suggests:
- Per-unit counters for anything still numbered program-wide in the text.
- Make the §2 decisions stdlib-local, each where it is cheap: freeze the collision set from
  stdlib types alone for stdlib code (the REPL already does this, `collision_set.ml:58-75`);
  count `Single_use_inline` references per unit class; give each HOF a separate budget for
  stdlib and user call sites. Each of these changes codegen, so each needs `ir-oracle`
  diffs reviewed and the benchmarks run.
- The `type_closure_hashes` gaps the 2026-12-02 check found (constructor order not hashed,
  short-vs-qualified name lookup) do not matter for P2's IR key. They matter for P4 and for the
  existing whole-binary key, and are filed separately (§7).

**Target:** a leaf edit in user code hits the stdlib object in ≥ 90% of the edit-sequence runs.

### P4 — Skip emitting the stdlib unit (only if P0 says emission dominates)

Compute a TIR-level key for the stdlib unit (parent §15's `fn_key`s over its members, plus a
digest of the stdlib-relevant program-wide inputs). On a TIR-key hit, take the stored `.o` and
the stored `.meta` and skip `emit_unit` for it. Soundness check: `MARCH_INCREMENTAL_VERIFY=1`
emits the unit anyway and compares the IR-text key with the one stored next to the TIR key. A
mismatch is a key bug, reported with both keys and the unit's members. One CI job runs the
native suite in verify mode. Start only after P3 has made the stdlib unit's text stable, since
the TIR key can't be more stable than the text it predicts.

### P5 — `--opt 2`

Splitting at `-O2` loses LLVM inlining of stdlib code into user code. Parent B5 covers it:
ThinLTO with a 3% benchmark gate, else `--opt 2/3` stays monolithic. Not needed for the dev loop.

## 4. Correctness summary

| Risk | Why it can't cause a stale object, or what catches it |
|---|---|
| A program-wide input missing from the key | P2 keys on IR text. Only P4 has this risk, and P4 has verify mode |
| Units disagree on ABI, tags, repr | Every unit is emitted fresh from one prepass in one run. P4 is the only step that reuses an unemitted unit, and its verify mode compares text |
| `linkonce_odr` copies differ, linker keeps one silently | Same prepass, same run. Add a debug check that hashes each helper's text per unit and fails on a difference |
| Program-wide table assumes one object (atom, fn table, drop registration, next one added) | P1 moves every finaliser input into `unit_ir`; P2's behaviour tests, not only link tests |
| Classifier wrong | Hit rate only |
| clang not deterministic for a given input | Key includes compiler identity, `cc --version` and flags, as `Runtime_archive` does today |

## 5. Effort

| Step | Estimate |
|---|---|
| P0 | ½–1 day |
| P1 | 2–3 weeks (4 PRs) |
| P2 | 1–1½ weeks |
| P3 | open-ended; a few days per fix |
| P4 | ~1 week, conditional |
| P5 | parent B5, conditional |

## 6. Open decisions

1. **Go criterion 2** (parent §3): who is in the edit loop, which command, and what latency would
   change how they work. On 2026-12-02 the maintainer asked to start planning this work. That
   counts as a signal, not yet as a named loop. P0 can run regardless. P1 should wait for an
   answer, since it is the large, hard-to-review step.
2. P2 and P4 go/no-go: from P0's numbers (§3 P0 exit rule).
3. Whether `--rc-trace` and `--debug-info` builds stay monolithic (simplest) or get per-unit
   support.

## 8. What P0 and the prototype found (2026-12-02)

Full numbers in `specs/plans/incremental-codegen-cas-baseline-4.md`; scripts in
`specs/plans/backend-object-cache-prototype/`. In short (4-vCPU x86 machine, topology leaf edit):

- **At `--opt 0`, clang is two thirds of the back end** (emit ~1.9 s, `clang -c` 4.3 s, link
  0.14 s). The fear in §1 that emission dominates the dev loop was wrong, so P2 helps the dev
  loop directly, and P4 is lower priority.
- **The stdlib unit is 95% of the IR** (2 981 of 3 141 functions, 20.9 of 21.8 MB). Compiling only
  the user unit takes 0.27 s at `-O0` (vs 4.28 s) and 1.2 s at `-O2` (vs 26.8 s). On a stdlib
  hit the leaf edit would go from ~11.8 s to ~7.8 s at `--opt 0` and from ~33 s to ~7.5 s at
  `--opt 2`.
- **A text-level split links and runs correctly** once external globals (the capability markers)
  are defined in one unit only. Output matched the monolithic binary on topology, three benches,
  a Map/Sort program and an atom + stdlib-panic program.
- **Hit rate is the hard part, and it is mostly P1's job.** Only the leaf edit leaves the stdlib
  unit byte-identical today. A new string, a new function or a new atom change nothing real, only
  numbering: emitter SSA names, block labels, `@.str<N>` and TIR temporaries (`_i<N>`, `$df<N>`)
  all come from program-wide counters. **P1 requirement added: no program-wide counter may reach
  a unit's text.** The remaining misses are the predicted ones: `Single_use_inline` (observed), new
  specialisations (membership) and the collision set (25 functions changed by one user type).
- **Splitting at `--opt 2` showed no measurable slowdown** in the programs tried (2.12 s vs 2.13 s on
  a Map/Sort program). Not the B5 gate, but the loss is not obviously large.
- Provenance gaps: drop glue, closure drops and actor glue record no provenance (P2 should add it,
  instead of the prototype's name rules); ~3 200 lowered functions have no span (dead in topology).
- Cheap emission win found on the way: the atom-table reference check costs 0.2 s per compile
  (`specs/todos/2026-12-02-atom-table-reference-scan.md`). Relaxing the OCaml GC
  (`OCAMLRUNPARAM=o=200`) saves ~0.6 s of the front half of the compile for +17% peak RSS;
  not adopted, just measured.

## 7. Follow-ups found while writing this (not blockers for P0–P2)

- `type_closure_hashes` (`lib/cas/pipeline.ml`) may miss module-declared types if bodies spell
  them by short name while `type_base` is keyed by qualified name; and constructor order is not
  hashed although tags are declaration indices (`serialize.ml:385-397`). If either is real, the
  existing post-TIR whole-binary key can serve a stale binary. Needs a red test before a todo.
- `Join_points.jp_counter` is process-global and never reset (`join_points.ml:140-143`). Harmless
  for machine code, but it makes IR text depend on what ran earlier in the process (REPL, LSP).
