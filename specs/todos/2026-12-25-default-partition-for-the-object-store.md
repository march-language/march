`[P1]` Make `module` the default unit partition for the object store, once its `llvm-emit` cost is gone (2026-12-25)

Filed with `specs/progress/2026-12-25-object-store.md` (package B5 of
`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`). B5 did not change
the default partition, on the owner's instruction. This is the measurement
and the recommendation.

## Why the partition decides what the store is worth

The store reuses a unit's object when the unit's IR text is the same as
before. The default partition (`default_units` in `bin/stage_backend.ml`)
cuts the program's functions into at most 8 units at positions chosen by
cumulative size. An edit that adds or removes a function, or changes sizes
enough, moves the cuts, and every unit after the first moved cut has other
text.

## Measured on forgepm

forgepm `3775d56`, dependencies as locked, `scripts/compile-time-bench.sh
--corpus forgepm --opt default --runs 1 --scenarios cold,edit_body,edit_type`,
three rounds with the five settings interleaved in each, on an otherwise idle
4-core Linux x86-64 machine (clang 18, z3 4.8.12). Medians of 3, seconds.
`forge build` compiles under `--hot-reload` and runs `march check` beside the
compile; `forge test` does neither (its rows end `tests-fail`: no Postgres
here; the compile is what is timed). The body edit adds a literal in
`reserved_names()`; the type edit adds a field to the `Email` record.

Columns: "unit compiles" is from the end of `llvm-emit` to the last unit
object (writing the IR files, the store lookup, clang on the units that
missed; cold, also the C runtime's own compile). "back end" is `llvm-emit`
plus that plus the link. "store off" is `MARCH_NO_OBJECT_STORE=1`.

| scenario | driver | partition | store | units reused | forge wall | llvm-emit | unit compiles | link | back end | compiler CPU | n |
|---|---|---|---|---|---|---|---|---|---|---|---|
| edit_body | forge build | default (8) | off | - | 34.6 | 5.6 | 2.8 | 0.6 | 8.9 | 45.1 | 3 |
| edit_body | forge build | default (8) | on | 7 of 8 | 34.4 | 5.8 | 1.6 | 0.6 | 8.0 | 37.6 | 3 |
| edit_body | forge build | provenance | on | 1 of 2 | 42.4 | 6.8 | 8.9 | 0.7 | 16.4 | 42.9 | 3 |
| edit_body | forge build | module | off | - | 37.6 | 7.0 | 3.9 | 0.6 | 11.5 | 53.3 | 3 |
| edit_body | forge build | module | on | 233 of 235 | 35.7 | 7.0 | 1.3 | 0.6 | 8.8 | 40.6 | 3 |
| edit_body | forge test | default (8) | off | - | 35.9 | 3.7 | 3.5 | 0.2 | 7.4 | 49.1 | 3 |
| edit_body | forge test | default (8) | on | 4 of 8 | 35.0 | 3.8 | 1.9 | 0.2 | 6.0 | 44.4 | 3 |
| edit_body | forge test | provenance | on | 1 of 2 | 46.9 | 5.4 | 12.1 | 0.3 | 17.9 | 47.7 | 3 |
| edit_body | forge test | module | off | - | 39.3 | 5.3 | 4.9 | 0.2 | 10.4 | 59.9 | 3 |
| edit_body | forge test | module | on | 262 of 266 | 37.4 | 5.4 | 2.7 | 0.2 | 8.5 | 44.1 | 3 |
| edit_type | forge build | default (8) | off | - | 35.3 | 5.7 | 2.7 | 0.6 | 9.2 | 45.7 | 3 |
| edit_type | forge build | default (8) | on | 0 of 8 | 36.1 | 5.8 | 3.0 | 0.7 | 9.5 | 47.1 | 3 |
| edit_type | forge build | provenance | on | 1 of 2 | 44.8 | 7.2 | 9.0 | 0.7 | 16.9 | 45.6 | 3 |
| edit_type | forge build | module | off | - | 37.3 | 6.9 | 4.0 | 0.6 | 11.5 | 52.9 | 3 |
| edit_type | forge build | module | on | 216 of 235 | 34.5 | 6.9 | 1.3 | 0.6 | 8.8 | 40.2 | 3 |
| edit_type | forge test | default (8) | off | - | 35.7 | 3.7 | 3.5 | 0.2 | 7.3 | 49.5 | 3 |
| edit_type | forge test | default (8) | on | 0 of 8 | 37.2 | 4.2 | 4.0 | 0.3 | 8.4 | 52.0 | 3 |
| edit_type | forge test | provenance | on | 1 of 2 | 47.6 | 5.4 | 12.0 | 0.3 | 17.7 | 48.3 | 3 |
| edit_type | forge test | module | off | - | 38.5 | 5.2 | 4.8 | 0.2 | 10.2 | 58.5 | 3 |
| edit_type | forge test | module | on | 245 of 266 | 36.4 | 5.3 | 2.7 | 0.2 | 8.2 | 45.7 | 3 |
| cold | forge build | default (8) | off | - | 53.6 | 5.6 | 9.3 | 0.6 | 15.6 | 78.2 | 3 |
| cold | forge build | default (8) | on | 0 of 8 | 52.7 | 5.9 | 9.3 | 0.5 | 15.7 | 76.9 | 3 |
| cold | forge build | provenance | on | 0 of 2 | 62.3 | 6.9 | 15.3 | 0.6 | 22.8 | 80.2 | 3 |
| cold | forge build | module | off | - | 55.7 | 7.0 | 10.4 | 0.6 | 17.9 | 85.1 | 3 |
| cold | forge build | module | on | 0 of 235 | 57.0 | 7.3 | 10.9 | 0.6 | 18.9 | 86.5 | 3 |
| cold | forge test | default (8) | off | - | 56.3 | 3.8 | 10.6 | 0.2 | 14.5 | 84.1 | 3 |
| cold | forge test | default (8) | on | 0 of 8 | 57.6 | 4.0 | 10.7 | 0.2 | 14.9 | 85.9 | 3 |
| cold | forge test | provenance | on | 0 of 2 | 67.0 | 5.7 | 18.6 | 0.2 | 24.5 | 83.3 | 3 |
| cold | forge test | module | off | - | 58.7 | 5.4 | 11.6 | 0.2 | 17.3 | 91.9 | 3 |
| cold | forge test | module | on | 0 of 266 | 60.7 | 5.5 | 12.2 | 0.2 | 18.0 | 95.5 | 3 |

What it shows:

- **Hit rate.** `module` (235 units for the server, 266 for the test binary)
  reuses 233 of 235 units after the body edit and 216 of 235 after the type
  edit. The size default (8 units) reuses 7 of 8 after the body edit under
  `forge build`, 4 of 8 under `forge test`, and **0 of 8 after the type
  edit**: the cuts moved, so every unit has other text. `provenance` (2
  units) reuses the stdlib's unit, 17% of the IR, and compiles the rest.
- **The clang step.** With the store it is 1.3 s under `module` for either
  edit (`forge build`), against 1.6 s (body) and 3.0 s (type) under the size
  default, and 2.7 to 2.8 s with no store. Under `forge test`: 2.7 s for
  `module`, 1.9 s and 4.0 s for the default, 3.5 s with no store.
- **CPU.** The store takes 7.5 s of compiler CPU off a body edit under the
  default (45.1 to 37.6 s) and 12.7 s under `module` (53.3 to 40.6 s). After
  a type edit the default saves nothing (45.7 to 47.1 s: it pays the lookup
  and stores eight new objects), `module` saves 12.7 s (52.9 to 40.2 s).
- **Wall time on four cores moves little**, because the parallel unit
  compiles had already cut the clang step to about 3 s of a 35 s build. The
  whole `forge build` is within a second of where it was for the default and
  for `module` with the store.
- **`module` costs 1.2 to 1.6 s more in `llvm-emit`** than 8 units (7.0
  against 5.6 to 5.8 s; each unit repeats the preamble and is scanned for
  cross-unit declares), and about 3 s more on a cold build (235 clang
  processes). That is why its back end after a body edit is 8.8 s against
  the default's 8.0 s although its clang step is shorter.
- **`provenance` is the slowest setting** in every row (back end 16 to 18 s
  after an edit): its one large unit is compiled by one clang.
- A cold build pays for the store with 0.1 to 1.0 s (hashing and storing).

## Recommendation

**`module`, but not yet; the size default stays until `module`'s
`llvm-emit` overhead is gone. Never `provenance`.**

- `module` is the only partition whose hit rate survives a type edit (216 of
  235 against 0 of 8) and it has the shortest clang step for both edits
  (1.3 s). On CPU it is the best after a type edit (40.2 s against 47.1 s)
  and 3 s behind the default after a body edit (40.6 against 37.6 s).
- Today its wall time is not better: back end 8.8 s for both edits under
  `forge build`, against the default's 8.0 s (body) and 9.5 s (type); under
  `forge test` 8.5 and 8.2 s against 6.0 and 8.4 s. The whole difference is
  `llvm-emit` (+1.2 to +1.6 s) and, under `forge test`, a clang step of
  2.7 s for the four units that changed (which four, and why they are large,
  was not looked into).
- So the switch pays once emission stops costing more per unit. With the
  default's `llvm-emit` and its own clang step, `module`'s back end would be
  about 7.6 s for both edits under `forge build`: better than the default on
  both.
- On a machine with fewer cores the clang step is a larger share (seven of
  the default's 8 units are about 7.5 s of clang CPU, which four cores hide),
  so `module` should be ahead there already. Not measured.

The larger remaining cost is `llvm-emit` itself: 5.6 to 7.0 s of the 8 to 9 s
back end, every unit written on every build although the store then discards
most of them. Skipping emission for a unit whose inputs did not change is the
next saving, and `module` is the partition that makes "this unit's inputs" a
thing one can name (the functions of one source file). That is a second
reason to head for `module`.

## Measured again with emission skipped (2026-12-26)

`specs/progress/2026-12-26-emit-skip.md`: a unit whose record and object the
store has is no longer emitted. Same machine class, forgepm `0ace563`, this
compiler for both rows, `MARCH_UNITS=module` and the default alternating, 5
runs each, `forge build`. Seconds, median (lowest-highest).

| scenario | driver | compiler | units reused | units not emitted | forge wall | compile wall | llvm-emit | unit compiles | link | back end | compiler CPU | n |
|---|---|---|---|---|---|---|---|---|---|---|---|---|
| edit_body | forge-build | default (8) | 7/8 | 7/8 | 33.3 (32.4-35.7) | 33.1 (32.2-35.5) | 3.2 (3.1-3.6) | 1.6 (1.5-2.4) | 0.6 (0.6-0.7) | 5.7 (5.3-6.4) | 33.0 (32.1-35.4) | 5 |
| edit_body | forge-build | module | 238/240 | 238/240 | 33.9 (32.3-36.7) | 33.7 (32.1-36.5) | 3.4 (3.2-3.5) | 1.3 (1.3-1.5) | 0.7 (0.6-0.8) | 5.3 (5.1-5.6) | 33.6 (32.0-36.5) | 5 |
| edit_type | forge-build | default (8) | 0/8 | 0/8 | 37.1 (35.7-42.1) | 36.9 (35.5-41.9) | 5.3 (4.9-6.4) | 3.2 (2.8-3.8) | 0.6 (0.5-0.7) | 9.3 (8.7-10.3) | 50.3 (48.3-55.5) | 5 |
| edit_type | forge-build | module | 221/240 | 0/240 | 37.4 (34.8-42.2) | 37.1 (34.6-42.0) | 6.3 (5.6-7.7) | 1.6 (1.3-1.8) | 0.7 (0.7-0.8) | 8.8 (7.6-10.0) | 45.4 (43.0-50.6) | 5 |

- Body edit: equal within noise. `module` leaves 238 of 240 units out and
  has the shorter clang step, but `llvm-emit` is 3.2 to 3.4 s under both:
  what is left of that stage is not unit emission.
- Type edit: equal within noise on wall time. `module` reuses 221 of 240
  objects (the size split: none) and saves 5 s of CPU, but no unit is left
  out of emission under either partition (the pre-emit key hashes every
  type), and emitting 240 units costs 1.0 s more than emitting 8.

**Still not the default.** The gate below ("`llvm-emit` with a few hundred
units must cost what 8 units cost") is met after a body edit and not after
a type edit. It will be met for both once a type edit leaves units out:
`specs/todos/2026-12-26-pre-emit-key-hashes-signatures-and-types-whole.md`.
Measure again then.

## What has to be true first (this is package B7)

- `MARCH_UNITS=module` over `scripts/units-oracle.sh` and the two-node
  scenarios is already green (`specs/progress/2026-12-23-march-units-split.md`,
  and this package's runs with the store). B7's soak gate in the plan (the
  `test_oracle` corpus and B3's cross-unit suite, cold, warm and after edits)
  still has to be run before the default changes.
- **`llvm-emit` with a few hundred units must cost what 8 units cost.** It
  is 1.2 to 1.6 s more on forgepm (above). Each unit repeats the preamble and
  is scanned for cross-unit declares; find which of the two it is and remove
  it. This is the gate for the switch.
- The link line has one object per unit. With `ld.lld` that is fine; check
  `ld64` on macOS with a few hundred objects.
- The shared unit still changes on every edit of a `--hot-reload` build
  (`specs/todos/2026-12-24-shared-unit-changes-on-every-edit.md`). Under
  `module` it also holds the first source file's functions. Give the
  program-wide tables a unit of their own, so that the unit that always
  changes is small.
- Small programs: the size floor (one unit under a TIR weight of 5,000) should
  stay, so a small program's build is the build it has today.
