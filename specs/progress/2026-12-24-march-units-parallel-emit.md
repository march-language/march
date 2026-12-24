# The units of a `MARCH_UNITS` build are emitted in parallel (2026-12-24)

Follows packages B3 and B3p of
`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`
(`specs/progress/2026-12-23-march-units-split.md`,
`specs/progress/2026-12-23-march-units-parallel-clang.md`). Experimental, and
only for a split build: with `MARCH_UNITS` unset nothing here runs.

B3p compiled the units with parallel `clang -c` but still wrote them one after
another, on one thread. Now the units after the first are emitted in forked
child processes while the compiler process emits the first one.

## The design

`Llvm_units.emit` takes two new optional arguments, `fork_map` and `jobs`.

1. The prepass runs once, as before.
2. The units after the first are cut into at most `jobs` runs of consecutive
   units, balanced by TIR size (one unit per run when there are no more units
   than jobs).
3. One child is forked per run. A child is a copy of the compiler as the
   prepass left it. For each of its units it does everything that depends on
   that unit alone: `emit_unit`, the unit's own preamble, init function and
   function table (`foreign_text`), the cross-unit declares (a scan of the
   text), and the driver's post-emission rewrite (`finish_ir`, the inline RC
   pass). It sends back the finished text and the unit's small summary (C
   symbols resolved, atoms, record drops, slot-id cells), marshalled over a
   pipe, and leaves with `_exit`.
4. Meanwhile the parent emits the first unit.
5. The parent reads the results in unit order, adds the children's C symbols
   to the process-wide set, builds the shared unit from the first unit and the
   summaries, and returns the texts in unit order.

`fork_map` is supplied by the driver (`units_fork_map` in `bin/main.ml`):
`lib/tir` is also linked into the browser build and does not use `Unix`.

Switches: `MARCH_UNITS_EMIT_JOBS=<n>` (default: `MARCH_UNITS_JOBS`, else one
per CPU; `1` is serial emission in the compiler process).
`MARCH_UNITS_EMIT_DEBUG` is for the tests: any value prints one line saying
how many children ran and whether their results were used, and `fail` makes
every child exit before it emits.

## Why `fork` and not domains

I checked the B3p note's list of process-wide state against the code
(`grep` for module-level `ref` and `Hashtbl.create` in `lib/tir/llvm_*.ml`,
`unwind.ml`, `provenance.ml`, `hot_reload.ml`, `tir_names.ml`):

| state | written during emission | read later | under `fork` |
|---|---|---|---|
| `Llvm_builtins.called_syms` | yes, by every unit | by the shared unit (capability markers), by the driver (codec flags, the static link set) | each child returns its set; the parent merges them before the shared unit is built |
| `Llvm_ctx._repr_audit` | only under `MARCH_REPR_AUDIT` | by `emit_shared` | emission stays serial in that mode |
| `Tir_verify` check 4 | no (reads facts) | raises from `emit_shared` | emission stays serial under `--verify-tir` |
| `Llvm_toplevel.dbg_*` (`--debug-info`) | yes | yes | such a build is one unit |
| `Unwind.table`, `fns_with_pads`, `active` | no: filled by the `unwind` stage | by every unit | inherited by the children |
| `Provenance`, `Hot_reload` tables, `Tir_names.fn_local_counters` | no | by every unit | inherited |
| a unit's own context (`Llvm_ctx.unit_ctx`) | yes | by that unit only | lives in the child |

So one table has to come back, and it is a set. Domains would need every row
made domain-safe, and the OCaml runtime's shared heap would put the emitter's
allocation (it builds a lot of short strings) under one minor-GC barrier.

## Why the text is the same as serial emission

- A unit's text is a function of the prepass facts and its own functions.
  Nothing a unit writes is read by another unit (the table above), so it does
  not matter that a child has not seen the units before its own.
- The union of the C symbols is the same set whichever process resolved them,
  and the shared unit sorts what it reads from it.
- A unit needs one fact from the shared unit: whether the program has function
  tables. The children use `Llvm_shared.fn_table_predicted` (the same
  conditions as the branch of `emit_shared` that asks for one). When the
  shared unit is built, the answer is compared; if it differs, everything is
  emitted again, serially. A wrong prediction costs time, not correctness.
- `finish_ir` is a function of the text, so running it in the child gives
  what the driver's call gave. For a shell node (`--shell-ident`) the driver
  needs the units' text before that rewrite, so there it still runs it itself.

Fall-backs, all to serial emission in the compiler process: `fork` refused, a
child that raised, exited non-zero, was killed or sent nothing, a count that
does not match, `--verify-tir`, `MARCH_REPR_AUDIT`, one emit job. An exception
raised during emission (`Ambiguous_iface_call`, a `failwith`) therefore still
surfaces from this process, from the serial rerun.

Deterministic: a child's output depends only on the state at the fork, and the
parent reads results in unit order.

## The checks

- `test/test_units.ml`, two new `Slow` cases. **Serial against parallel**:
  for a plain build, a `--hot-reload` build and a `--test` build, under
  `MARCH_UNITS=2`, `3` and `module`, every unit file emitted with 2 and with 4
  emit jobs equals the file one job emits, and the compiler's debug line shows
  that children did the work. **Fall-back**: with every child failing, the
  build succeeds from the compiler process with the same files; `--verify-tir`
  starts no child.
- `scripts/units-emit-oracle.sh`, new: the same comparison over every
  `bench/*.march` and `test/native/*.march`. It also fails a program whose
  second run did not emit in children.
- **Proven red.** With the merge of the children's C symbols removed (and
  their lists emptied), the test fails at once: `MARCH_UNITS=2, 2 jobs: unit 0
  differs from serial emission` (the shared unit loses capability markers).

Results (x86-64 Linux, 4 cores):

- `scripts/units-emit-oracle.sh --units "4 module"`: **1 147 builds
  identical**, 0 different (43 are one unit under that setting, 68 do not
  compile alone).
- forgepm `3775d56`, the `forge build` compile (`--hot-reload Forgepm`): with
  `MARCH_UNITS=4`, `8` and `module` (235 units), every unit file is
  byte-identical between 1 and 4 emit jobs.

Other validation (same machine, clang 18, z3 4.16.0):

- **`MARCH_UNITS` unset does not change.** `scripts/ir-oracle.sh` at its
  default flags, baseline recorded with the B2b compiler and checked with
  this one: IR identical across 656 programs. (The release gate against
  `main` is B2b's; this change does not touch one-unit emission.)
- **Determinism.** `MARCH_UNITS=4 scripts/determinism-oracle.sh --corpus
  small`: deterministic across 35 programs and 4 conditions, the units
  emitted in children.
- **Suites with `MARCH_UNITS=2` in the environment**, so that every native
  compile they make is split and its second unit emitted in a child:
  `run_stdlib` 81 of 81 groups (it includes the sanitizer build),
  `run_codegen` 115 of 116, `run_compiler` 117 of 119 on the first run. The
  three other groups failed for reasons in my checkout, not in the build:
  two read the staged stdlib, which a build of single targets had not staged
  (both pass once `@test/stage-source-trees` is built), and one case of
  `llvm_ir_validity_gate` asserts that a path "outside the temp root" is
  refused, while the checkout itself was under `/tmp` (it fails there with
  the switch unset too; the gate's corpus cases pass).
- **Hot deploys.** `scripts/two-node.sh` with `MARCH_UNITS=4`, the 18
  scenarios B2b ran (`hot_new_slot`, `hcr_rollback`, `control_forge_deploy`,
  ...): 18 of 18 pass.

## Measured on forgepm

forgepm `3775d56`, `scripts/compile-time-bench.sh --corpus forgepm --opt
default --runs 1 --scenarios cold,edit_body --drivers build`, three rounds,
the six settings interleaved within each round. The base is `main` at
`fb6018e2`; "this" is this branch (which also has B2b). Medians of 3, seconds;
`llvm-emit` and `clang` are differences of `--timings` stamps (wall clock, the
check runs beside the compile). Rows:
`bench/results/2026-12-24-compile-time-x86_64-forgepm-parallel-emit.tsv`.
The bench gained `--drivers build|test|build,test` so a round can skip
`forge test`.

| scenario | `MARCH_UNITS` | compiler | forge wall | llvm-emit | clang | link | back end | compiler CPU |
|---|---|---|---|---|---|---|---|---|
| edit_body | unset | base | 42.8 | 5.5 | 9.9 | (in clang) | 15.4 | 42.5 |
| edit_body | unset | this | 41.8 | 6.0 | 10.0 | (in clang) | 16.3 | 41.5 |
| edit_body | 4 | base | 37.6 | 6.1 | 3.5 | 0.5 | 10.1 | 45.6 |
| edit_body | 4 | this | 33.5 | 4.9 | 3.2 | 0.5 | 8.6 | 43.9 |
| edit_body | 8 | base | 39.9 | 8.1 | 3.2 | 0.5 | 11.8 | 48.1 |
| edit_body | 8 | this | 35.9 | 5.2 | 3.1 | 0.5 | 9.0 | 48.3 |
| cold | unset | base | 56.0 | 6.4 | 16.4 | (in clang) | 22.9 | 68.9 |
| cold | unset | this | 57.6 | 5.6 | 17.7 | (in clang) | 23.2 | 70.8 |
| cold | 4 | base | 53.5 | 7.7 | 9.7 | 0.5 | 18.1 | 74.8 |
| cold | 4 | this | 45.7 | 4.8 | 9.5 | 0.5 | 14.8 | 68.8 |
| cold | 8 | base | 52.7 | 7.3 | 10.2 | 0.5 | 18.7 | 75.9 |
| cold | 8 | this | 54.3 | 6.4 | 10.3 | 0.6 | 17.5 | 82.0 |

The three `llvm-emit` readings behind each median (s):

| scenario | `MARCH_UNITS` | base | this |
|---|---|---|---|
| edit_body | unset | 5.5, 6.2, 5.4 | 6.0, 6.3, 5.5 |
| edit_body | 4 | 6.2, 6.1, 6.0 | 4.9, 6.9, 4.7 |
| edit_body | 8 | 8.1, 9.4, 6.5 | 5.8, 5.2, 5.1 |
| cold | unset | 5.8, 6.4, 6.4 | 6.1, 5.3, 5.6 |
| cold | 4 | 10.6, 7.7, 6.1 | 4.8, 5.3, 4.4 |
| cold | 8 | 9.0, 7.3, 7.2 | 6.5, 6.4, 5.3 |

What it shows:

- After a body edit `llvm-emit` goes from 6.1 s to 4.9 s with 4 units and
  from 8.1 s to 5.2 s with 8. `forge build` is 4 s shorter in both (37.6 to
  33.5 s, 39.9 to 35.9 s).
- With `MARCH_UNITS` unset the stage is the same within the noise (5.4 to
  6.2 s against 5.5 to 6.3 s), as it must be: nothing here runs.
- One reading with 4 units is 6.9 s, above the base's. Single rounds move by
  that much on this machine; the medians are from three.
- The gain is smaller than the B3p note's estimate (about 7 s to 2 or 3 s),
  because less of the stage is unit emission than that note assumed. The
  stage, timed once on a loaded machine with 4 units (9.0 s in that run):

  | part | seconds | now |
  |---|---|---|
  | hot-reload slot hashes, ABI signatures, manifest (before the cache lookup) | 1.5 | serial |
  | cache lookup and prepass | 0.6 | serial |
  | the four units' functions (`emit_unit`) | 3.8 | parallel |
  | the shared unit (`emit_shared`) | 0.3 | serial |
  | other units' preamble, function table, cross-unit declares | 1.0 | parallel |
  | hot-reload metadata appended to the shared unit | 0.4 | serial |
  | `finish_ir` (inline RC rewrite) over all units | 1.4 | parallel for the other units |

  About 6 of the 9 s is per unit. The rest is per program, and it is what
  the stage costs now.
- Memory: peak PSS of the compiler and its children is 1.6 GB with one emit
  job, 1.8 GB with 4 units and 4 jobs, 2.0 GB with 8 units, 2.3 GB with
  `module` (235 units in 4 children). The summed RSS is 4.8 to 6.0 GB, but
  most of it is the parent's heap shared copy-on-write. A child sets
  `space_overhead` to 1000 so that it does not start a major collection,
  which would mark, and so copy, the heap it shares.

## Not done

- A child could start its own `clang -c` as soon as its unit is written, so
  that emission and compilation overlap. The driver would have to give up the
  order "all IR, then all compiles".
- The serial 3 s: the hot-reload hashes and the shared unit.
- `fork` is not available on Windows; emission is serial there.
