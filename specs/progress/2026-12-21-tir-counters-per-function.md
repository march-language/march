# The passes after lowering number their names per function, below -O2 (2026-12-21)

Package B2a of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`. The lane caches compiled
objects per unit, keyed on the unit's exact IR text, which works only if editing one function
does not rename temporaries in others. `2026-11-26-function-local-fresh-counters.md` made
lowering, TRMC and the authority-capture pass number per function. This does the passes it left:
Perceus, Drop, `Join_points`, NativeArray fusion, the inliner and two authority passes.

## Release builds keep their numbering

The 2026-11-26 change renumbered **every** build. It could not do otherwise: `--opt N` is the
level handed to clang and no TIR pass reads it, so there was no release/dev distinction to make.
(Its IR-corpus comparison ran at the default level, which is `-O2`.)

The plan now requires a release build to emit the bytes it emitted before. So this change is a
switch, `Tir_names.fn_local_counters`, off by default:

- **off**: each pass takes exactly the path it took before. The helpers that scope a counter
  (`Tir_names.fn_counter_scope`, `fn_counter_resume`, `Drop.fn_scope`, `Inline.with_host`) are
  `f ()` and nothing else.
- **on**: the counter is 0 at the start of each function and gets its previous value back at
  the end.

The driver sets it once, after argument parsing and before any pass
(`fn_local_counters_requested` in `bin/main.ml`): on for a native build whose effective clang
level is below 2, off for `-O2`/`-O3`, and off for hot-reload, `--compile-so` and JS builds, which
never take the per-unit path. Today the default level is 2, so a plain `march --compile` is
unchanged; once `--compile` defaults to `-O0` (package Q1) the dev build picks the new numbering
up without another change, because the test reads `effective_opt ()`. The REPL, the JIT, the LSP
and the in-process tests never set it. `MARCH_FN_LOCAL_COUNTERS=0|1` forces either numbering at
any level, for A/B runs; the setting is in the CAS key (`fnlocal`).

Two numbering schemes in Perceus and Drop sounded like the risky part. It is not two schemes:
the difference is the value a counter has when a function starts. Nothing else in either pass
reads the switch, and the A/B run below shows no instruction moves between the two.

## Inventory

Every source of a numbered name in `lib/tir/` outside `llvm_*` (the emitter's own counters are
package B2b).

| pass | names | counter | reset before this | per function before? | now |
|---|---|---|---|---|---|
| lowering (`Lower_state`) | `$t7` `$f3` `$f_x2` `$p1` `$guard2` `$jp_clo4` `$spawned1` `$mbox_set1`; `$top_t7` | `_fn_counter`, `_module_counter` | per function body / per module | yes (2026-11-26) | unchanged |
| lowering | `$lam3_Host`, join points, thunks | `fresh_nested_name` | by host and ordinal | yes | unchanged |
| `Lower_decls` | `$mlet2` | local | per function | yes | unchanged |
| `Trmc` | `$trmc4` | `trmc_ctr` | per function | yes (2026-11-26) | unchanged |
| `Auth_rt.captures` | `$auth_cap1` … | local | per function | yes (2026-11-26) | unchanged |
| `Auth_rt.hop_tail_calls` | `$hop_l1` `$hop_in1` | local `counter` | once per module | no | **per function, with the switch** |
| `Auth_rt.grants` | `$grant_l1` `$grant_saved1` `$grant_result1` `$grant_unit1` | local `counter` | once per module | no | **per function, with the switch** |
| `Auth_rt` | `$foreign_p0` `$grant_p0` `$edge_a0` `$edge_p0` `$edge_l0` | none: parameter position | | yes | unchanged |
| `Mono` | `go$mi2`, `$iface_arg0` | per letrec group / position | | yes | unchanged |
| `Fusion` (stream) | `$fused_mf_<host>_0` | `gensym_ordinals` | by host and kind | yes | unchanged |
| `Fusion.run_nativearr` | `$nafuse_x3` `$nafuse_w2` `$nafuse_cb4` `$nafuse_lam5` | `na_ctr` | once per module | no | **per function, with the switch** |
| `Html_dps` | `$xs$hb4`, and symbols `<owner>$slot$hb3` `<owner>$each$hb5` `<g>$hbslot$hb6` | `counter` | **never** (process lifetime) | no | left: `specs/todos/2026-12-21-html-dps-names-are-process-wide.md` |
| `Defun` | lambda uid `0_Host` | `host_k` | per host | yes | unchanged |
| `Hof_spec` | `g$hspec$1_<tag>` | none: argument position | | yes | unchanged |
| `Join_points.run_pre` | `$jp3_x` | `jp_counter` | **never** (process lifetime) | no | **per function, with the switch** |
| Perceus | `$rc_12` | `Perceus_core._rc_fresh_ctr` | once per module | no | **per function, with the switch** |
| Perceus (`rename_borrowed_shadows`) | `s_b1` | local | per function | yes | unchanged |
| Perceus owned clones | `f$own0_2` | none: parameter positions | | yes | unchanged |
| `Drop` | `$dx4` `$df5` `$db6` `$dlast7` `$dfree8` `$dp9` `$dnest10` `$ddepth11` `$cres12` `$cfree13` `$cub14` | `env.ctr` | once per `Drop.run` | no | **per function, with the switch** |
| `Drop` | `$cap1` `$cub1` (in `$clodrop$…`), `$a`, `$s_<field>` | none: capture index / fixed | | yes | unchanged |
| `Inline`, `Single_use_inline` | `x_i85` | `Inline.gensym` | **never** (process lifetime) | no | **per host, with the switch** |
| `Trmc` | `$dst` | fixed | | yes | unchanged |
| `Js_emit` | `x$s3` | `ctx.shadow_ctr` | per module | no | left: JS backend, never per-unit |

Not names: the SCC indices of `Borrow` and `Inline`, `Tir_verify_rc`'s class ids, `Opt`'s
iteration count.

The review's three sites were right (`inline.ml:152`, `join_points.ml:140-143`, `drop.ml:215`).
It missed `Fusion.na_ctr`, the two `Auth_rt` counters and `Html_dps`. Three of the counters
(`Inline`, `Join_points`, `Html_dps`) were never reset at all, so a process that compiles two
modules numbered the second from where the first stopped; one compiler run per program hid it.

## How each pass does it

- **Perceus.** Every `$rc_` name is minted inside `Perceus.insert_rc` (RC insertion for one
  function; `dup_field_results` and the three post-passes are called from it, and it is not
  re-entered). It runs under `fn_counter_scope _rc_fresh_ctr`. An owned clone (`f$own…`) is its
  own function with its own scope.
- **Drop.** `env.ctr` serves both the functions Drop rewrites and the ones it builds, and
  `drop_fn_for` builds a child type's drop function in the middle of its parent's (and in the
  middle of whichever user function first needs it). `Drop.fn_scope` saves and restores, so
  scopes nest: around each user function's rewrite, each `__drop$T` (with its depth-taking twin,
  one scope for the pair), each `$clodrop$…` and each `$actordrop$…`. A `__drop$T`'s text now
  depends on `T` alone, not on which function happened to need it first.
- **Join_points.** `run_pre` is a fixpoint over the module, so a function is visited once per
  round. `fn_counter_resume` keeps each function's count in a table for the duration of one
  `run_pre`: round two continues the function's sequence instead of minting a second `$jp1_x`.
- **NativeArray fusion.** One scope per function rewritten. A composed callback becomes
  a top-level symbol, and with per-function numbers two hosts would both mint `$nafuse_lam1`, so
  with the switch on its name carries the host: `$nafuse_lam<n>_<host>` (the symbol after Defun
  is `$nafuse_lam2_<host>$apply$0_<host>`). `Provenance` is keyed by that name and stays
  one-to-one. With the switch off the name is `$nafuse_lam<n>`, as before.
- **Authority passes.** One scope per function whose tail calls are rewritten, and per function
  whose module-initialiser lambdas get a grant prologue.
- **The inliner.** See the next section.

## Uniqueness inside a function

A name must still be unique in its function after bodies are copied between functions.

- **Clones** (Perceus `f$own…`, `Hof_spec`, `Html_dps` variants, TRMC `$dps`) copy a whole
  function under a new name. Nothing is merged, and each is numbered as its own function.
- **The inliner** copies a callee's body into a host and renames every binder of the copy
  (parameters, lets, letrec functions, branch binders) to `<name>_i<n>`. Before, `<n>` came from
  one counter for the whole process, which made every instance unique program-wide. With the
  switch, `<n>` comes from the HOST: `Inline.with_host` brackets each top-level function in
  `Inline.run` and `Single_use_inline.run`, and `host_counters` carries each host's count across
  both passes and the iterations of `Opt.run` (cleared when `Opt.run` starts).
  Uniqueness no longer follows from a global sequence, so it is checked: a candidate is skipped
  while the host already uses that spelling. The host's names (its own body and parameters) are
  read once, when the first inline into it happens, and every instance minted is added. That
  covers a source variable that looks like an instance (`y_i1`), a callee body that already
  carries instances (`x_i3` becomes `x_i3_i7`), and a second `Opt.run` over the same module.
  So after inlining, a callee's `$rc_1` is `$rc_1_i4` in the host and cannot meet the host's own
  `$rc_1`.
- **Mutual TCO** is still the one place two top-level functions' locals share an LLVM function
  (`__mutco_…`). The emitter's slot table suffixes the second use of a slot name
  (`Llvm_ctx.local_names`), as it has done for `$t3` since 2026-11-26 and for source names
  always. With the switch on, `$rc_1` and `$t1_i1` can now repeat there too.

## Tests

`test/test_fresh_names.ml`, five new cases (suite `fresh-names` in `run_codegen`). The fixture
has nine functions; `edited` comes first and has two bodies of equal line count, the second
minting more names of every kind.

1. **An edit leaves other functions' TIR alone**, at four stages: after `Join_points.run_pre`,
   after Perceus, after Drop, and the final module (after the inliner). For each stage it first
   checks that an unedited function does bind a name of that pass's spelling, so the comparison
   is not vacuous. Failed at `tir-join-points-pre` before the change.
2. **Release numbering is module-wide**: with the switch off the same edit renames, at each of
   the four stages, the names of that stage's spelling in another function; Perceus's numbers
   are `1..n` over the module with none repeated; with the switch on `$rc_1` is minted more than
   once. Also asserts the switch is off unless something sets it.
3. **Numbered binders stay unique** in every function of the final module, both bodies.
4. **The inliner avoids names the host has**: a host with a parameter `x_i1` and a local `y_i2`,
   checked straight after each inlining pass (Cprop erases the evidence later). With the
   host-name check removed it fails with `["x_i1"; "y_i2"]` bound twice.
5. **The driver** (`Slow`, one compiler run per program): `other`'s fused NativeArray callback
   is `$nafuse_lam2_other$apply$0_other` at `--opt 0` whether `edited` has a two-link or a three-link
   chain; at `--opt 2` it is `$nafuse_lam5…` and `$nafuse_lam8…`.

`test/snapshots/` did not change: the snapshot runner never sets the switch.
`Auth_rt`'s two counters have no case of their own; the A/B run below covers
`test/snapshots/src/auth_tail_hop.march`.

## Guards

All on arm64 macOS, 2026-12-21, with other sessions loading the machine (load average 15 to 60).

**Release regression gate.** `scripts/ir-oracle.sh` passes no `--opt`, so it runs at the default
level, which is `-O2` today. (On `test/native/nativearr_map_fusion.march`, `--opt 2`, `--opt 3`
and no flag emit the same bytes, `--opt 0` and `--opt 1` emit the same bytes as each other, and
`--opt 0` with `MARCH_FN_LOCAL_COUNTERS=0` emits the release bytes: the level changes the IR text
only through this switch.) Baseline recorded with a compiler built from the
merge-base (`3d2ea5ac5`, `git archive` export), then the same script with this tree's compiler:
**644 programs emitted, 8 skipped, both manifests byte-identical.** The gate goes red on a
renumbering: the forced per-function run below changes 639 of the 644 hashes.

**Per-function against module-wide, same compiler.** `MARCH_FN_LOCAL_COUNTERS=1` against unset,
compared with `scripts/ir-canon-diff.sh` (which masks minted counters; its list gained
`$dnest`, `$ddepth`, `$cub`, `$hop_l`, `$hop_in`, `$grant_<kind>`, and the host suffix of `$nafuse_lam<n>_<host>`):

| programs | |
|---|---|
| 609 | identical after masking |
| 35 | differ only in the emitter's duplicate-slot suffix (`%$rc_1.addr` against `%$rc_1_1.addr`), all inside 7 distinct `__mutco_…` functions (53 occurrences) |

With that suffix removed the 35 are identical too. No instruction, callee, constant or release
moved between the two numberings.

**Determinism.** `scripts/determinism-oracle.sh --corpus small`: deterministic across 35 programs
and four conditions, `examples/topology_app` included, both with the switch unset and with
`MARCH_FN_LOCAL_COUNTERS=1`.

**Benchmarks**, `--compile --opt 2`, merge-base compiler / this compiler / this compiler with
per-function numbering forced, three interleaved rounds (the first is warm-up):
`tree_transform` 0.62–0.63 s / 0.63–0.64 s / 0.63–0.64 s, output `104857600` each;
`list_ops` 0.056–0.061 s / 0.062–0.066 s / 0.056–0.066 s, output `333333666666` each. The
release IR is byte-identical, so the first two are the same program.

**Suites.** `scripts/run-tests.sh` with a private `TMPDIR` and `HOME`, every suite but
`refinecheck` (nothing here reaches it): all pass except one `test_jit` case, `jit_file 4`, which
reads `test/native/user_eq_dispatch.march` from `_build` where `run-tests.sh` does not stage it;
staged by hand it passes. The codegen suite was also run with `MARCH_FN_LOCAL_COUNTERS=1`, so
its compiled programs were built and executed with per-function numbering.

**Sanitizer: not run.** ASAN cannot start on this machine (the endpoint agent hangs its shadow
memory set-up) and no Linux image with the toolchain was at hand. What stands in for it: the A/B
run shows the per-function build executes the same instructions as the release build, renamed.

## Left

- `Html_dps`: `specs/todos/2026-12-21-html-dps-names-are-process-wide.md`.
- The emitter's registers, labels and string-pool indices are still module-wide (package B2b),
  so a dev build's `.ll` still changes outside the edited function. This change removes the TIR
  half of that.
- The three items "Left as it is" in `2026-11-26-function-local-fresh-counters.md`. Its first
  (the inliner's counter is never reset) is fixed for builds with the switch on.
