`[P3]` The pre-emit key hashes every signature and every type: an edit that adds a function or a type emits every unit (2026-12-26)

Filed with `specs/progress/2026-12-26-emit-skip.md`.

**Measured on 2027-01-01: not worth building now.** A perfect key would save about 2 s of emission for
the best realistic edit, and about 0.1 s of the `forge build`. See "What it would save" below, and when
to look again.

A split dev build leaves a unit out of emission when the object store has a
record under the unit's pre-emit key (`lib/cas/unit_key.ml`). The key hashes,
whole:

- the program without function bodies: every function's name, parameters and
  return type, in order, and every type and extern;
- the emitter's fact tables (constructor info, the kind table, top-level
  function signatures, ...);
- the tables earlier passes leave for emission (borrowed parameters, which
  functions have unwind pads, hot-reload slot names, ...).

So an edit leaves the other units' keys alone only when it changes none of
those. Adding or removing a function, a lambda, a specialisation or a type,
changing a signature, a borrow mode, or whether a function has an unwind pad:
each changes the program digest, and every unit is emitted, as before this
work. The object store still matches the texts that did not change, so clang
runs on the changed units only.

On forgepm: the body edit of `scripts/compile-time-bench.sh` (a literal)
leaves 7 of 8 units out. The type edit (a record gains a field) leaves none
out, under any partition.

What would fix it: trace those tables instead of hashing them, as source
positions are traced already (`lib/tir/emit_trace.ml`). A unit's record then
lists the signatures and types its emission looked up, and holds while those
answer the same.

- The function-keyed tables of `Llvm_ctx.ctx` are read at about 80 sites
  (`top_fns` 32, `top_fn_ret_ty` 11, `unqualified_fns` 9, `hr_names` 7,
  `top_fn_param_tys` 5, `top_fn_nparams` 4, `native_vec_params` 4, ...). Give
  them a table type whose `find_opt` and `mem` record the lookup; the type
  checker then finds every site.
- The type-keyed ones: `ctor_info` 23 sites, `type_params` 10, `k_table` 69
  through `Kind`'s own functions (trace inside `Kind`).
- `Llvm_units.cross_declares` walks `tm_fns` in program order to print the
  declares a unit needs. Sort by name instead, or the order of other units'
  functions stays an input.
- `Clo_flags.table`, `Unwind.fns_with_pads`: one accessor each.
- Negative lookups must be recorded too (a name that was not a top-level
  function and now is).

Measure first how often it would pay: over a week of real edits to forgepm,
how many builds changed the program digest (`MARCH_EMIT_SKIP_DEBUG=<file>`
writes one line per hashed input; `diff` two builds' files).

## What it would save (measured 2027-01-01)

March at `d8c20a91`, forgepm at `0ace563` (two local changes so that it builds: the compiler pin removed, and
`main` in `forge/migrate.march` renamed), dev `forge build`, 8 units, 4 cores. Every build starts from a
store that holds the program before the edit, with the typecheck layer warm.

**Each kind of edit.** Unit 0 is the shared unit; it is always emitted and compiled. "Emission" is the wait
for the units and the shared unit (`MARCH_EMIT_PROF=1`, `shared`). The rest of the stage (prepass, keys,
the driver's rewrites) is about 1.0 s (0.7 to 1.6) for every edit.

| edit | units emitted | units compiled | emitted, but the same text | emission |
|---|---|---|---|---|
| body (a literal) | 0-2 | 0-2 | none | 1.5 s |
| signature of a public function | all | 0-2 | 5 of 7 | 3.7 s |
| added private function | all | all | 0 of 7 | 3.9 s |
| added public function | all | 0-3 | 4 of 7 | 3.6 s |
| added record field | all | all | 0 of 7 | 3.2 s |
| added type, with a function on it | all | 0-6 | 1 of 7 | 3.8 s |

(Signature, public function and type: median of 6 builds. The others: one build.)

Why a unit that nobody edited gets another text, and so could not be left out under any key:

- Added private function: one function moves across each of the six cuts between units 1 and 7
  (`2026-12-28-unit-cuts-move-with-weight.md`). Nothing else changed in those units.
- Added field: specialised functions have the record's shape in their names, in units 3 to 7.
- Any new type or constructor: a unit that describes constructors holds the table of every constructor in
  the program (`@.ctordescstr`, 64 KB here). One of the six changed units differed in that line alone.

**Real edits.** 53 single hunks from forgepm's history, chosen at random, each undone at HEAD. 25 still
compile, and one of those compiles to the same program as before. Of the other 24, 19 (79%) change the
program digest, so these edits are common. But of those 19, on average 2.1 of the 7 units keep their text
(0 in eight of them, never more than 5).
What changed: functions' signatures or order 14, `clo_flags` and `perceus_core.fn_ret_tys` 12, types 5,
`view.caps` 4 (three of them nothing else).

**The best case, timed.** One edit, built again and again in two states: as today, and with the records of
the units whose text did not change put into the store first. The second is what a perfect key would give,
with tracing at no cost. The signature edit (5 of 7 units), 15 pairs, alternating order:

| | today, median (range) | perfect key, median (range) | mean saving (95% interval) |
|---|---|---|---|
| emission | 3.40 s (3.18-4.23) | 1.36 s (1.16-1.77) | 2.09 s (1.92 to 2.26) |
| CPU time, all processes | 58.9 s (53.2-64.5) | 55.1 s (51.2-63.1) | 3.2 s (1.6 to 4.8) |
| `march --compile` | 18.2 s (16.4-19.6) | 17.4 s (16.2-20.6) | 0.64 s (0.04 to 1.18) |
| whole `forge build` | 19.1 s (17.6-21.6) | 18.8 s (17.9-20.7) | 0.12 s (-0.66 to 0.96) |

Little of it reaches the user because nothing waits for emission. The proofs run beside code generation and
ended 0.6 to 4.4 s after the last unit was emitted, and the link waits for them. `march check` runs beside
the compile and was the last to finish in 24 of the 30 builds.

**When to look again:** when the proofs and `march check` end before emission does (a program with few
proofs, or after they get faster), and after the unit cuts stop moving. Until they do, most edits that
change the digest change most units too. The cheapest part is `view.caps`, which is hashed whole although
only a change in who uses a capability moves it.
