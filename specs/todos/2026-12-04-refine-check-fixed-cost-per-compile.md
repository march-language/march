`[P3]` # Refinement check costs ~0.5 s on every compile, even of a program with no refinements

Found while looking at CI run times (`2026-12-04-ci-refinecheck-heavy-groups-first.md`). A warm
`march --compile --opt 2` of a 10-line program (`test/native/range_reduce.march`, private
`HOME` with the stdlib caches already built, pinned z3 4.16.0 on PATH) takes ~1.4 s wall.
Split with temporary `stamp`s around the passes inside the `typecheck` stage of
`bin/main.ml` (the stage's one stamp covers all of them):

| part of the `typecheck` stamp | time |
|---|---|
| `Typecheck.check_module_full` (stdlib seeded from the tcenv cache) | ~0.35 s |
| `Refine_check.check_module` | **~0.53 s** |
| division/overflow safety, panic surface, cap infer | ~0.05 s |

Lower + LLVM emit + clang are another ~0.4 s. So the refinement checker is ~35-40% of a
warm compile of a program that has nothing for it to check. `skip_stdlib_bodies`
(`2026-11-29-refine-skip-stdlib-bodies.md`) is already on here (z3 is healthy); the cost
left is the prewalk phases over the whole stdlib (reflection install, lemma gating,
element-return gating, the induction-hypothesis walk, termination planning). Without a
healthy z3 the skip is off and the pass takes ~1.0 s.

Why it matters: CI compiles thousands of small programs. The macOS `test` job alone runs
~450 `march --compile` fixture builds before its first suite starts (11 of its first 14
minutes, December 2026), and the Linux shards, the ASAN gate and two-node do the same kind
of work. At ~0.5 s each that is minutes of runner CPU per job.

## Measured further (2026-12-04, same setup)

**Share of real compiles.** All 463 `test/native/*.march`, `--compile --opt 2`, 4 at a time,
private warm `HOME`: the refinement pass is 416 of 1595 process-seconds (**26%**). Per
compile (426 that built with default flags): refine p10 0.61 s, p50 0.80 s, p90 1.29 s;
whole compile p50 2.4 s. The p10 is the fixed cost: ~25% of a typical fixture compile.

**Where it goes.** Temporary timers between the phases of `check_module_pass` on a warm
`--check` of a 10-line program (seconds, two runs):

| phase (code between the markers) | time |
|---|---|
| `Refine_term.analyze` over the whole program (forced by `diverges_conflicts`: the stdlib has `@[diverges]` fns and measures; `Refine_reflect.install` needs it anyway) | 0.12 |
| reflection install (`Refine_reflect.install`: R1-R11 analysis and logic definitions of every reflectable fn) | 0.19-0.24 |
| lemma gating / manifest | 0.04 |
| induction-hypothesis prep and walk | 0.08 |
| termination planning | 0.02 |
| final walk (stdlib bodies already skipped) | 0.05-0.06 |

Every row is dominated by the stdlib, whose answer is the same on every compile.

**Whole-compile profile** (perf, DWARF stacks; the switch has no frame pointers, so OCaml
callers are not attributed): polymorphic `compare_val` 12%, `caml_hash` 8%, GC marking 8%
(plus minor GC), `Hashtbl.find_opt` 2.5%. That points at polymorphic hashtables and
`compare` on structured keys (spans, strings) spread across many passes, not one hot loop.
A profile with frame pointers (`ocaml-option-fp` switch) would name them.

**`--check` only:** `Cap_static.check_program` (9%) and `Contract_pipeline` (7%) called
`Lower.lower_module` without `~lazy_bodies`, so a `--check` lowered the whole stdlib eagerly.
Fixed 2026-12-05 (`specs/progress/2026-12-05-check-lazy-stdlib-lowering.md`): `--check` now
lowers lazily, as `--compile` does. The refinement pass's own cost above is unchanged.

**Skip when nothing to check: done 2026-12-05**
(`specs/progress/2026-12-05-refine-skip-when-nothing-to-check.md`). A program with no
refinement, proof, assertion, `cap` or proof attribute of its own that mentions no stdlib name
with a precondition skips the pass: ~0.65 s → ~0.03 s. It engages on 274 of the 463
`test/native` programs. What stays open is the cost for the rest:

- Cache the prewalk's stdlib-only results next to the stdlib tcenv cache (same key: the
  compiler digest and the stdlib sources). Unmeasured; the phases fill many global tables, so
  this is a larger change.
- Raise the skip's share: resolve a qualified mention (`List.size`) against the stdlib module
  instead of matching the bare name (mind aliases), and let `march test` pass
  `?skip_stdlib_bodies`.

Any change here must keep `scripts/refine-oracle.sh` and `scripts/ir-oracle.sh` green
(slot hashes fold in reflected logic hashes).
