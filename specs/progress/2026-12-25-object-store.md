# The object store: a dev build compiles only the units that changed (2026-12-25)

Package B5 of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`, PR 2
(PR 1 moved the back end to `bin/stage_backend.ml`:
`specs/progress/2026-12-25-stage-backend-code-motion.md`). Needs B3, B3p, B2b,
B4, C2 and the units default, all merged.

A dev build that is split into units (`MARCH_UNITS`, or the default for a
program of TIR weight 5,000 or more) ran `clang -c` on every unit, every time.
It now keeps each unit's object in a content-addressed store and, on the next
build, links the stored object of every unit whose IR text is the same.

## What it does

- New `lib/cas/object_store.ml`. Store: `~/.march/cas/objects-v1/`,
  `<2 hex>/<62 hex>.o` with a `.sum` (BLAKE3 of the object) beside it, and
  `tmp/` for builds in progress.
- `Stage_backend.run`, for a split build: compute each unit's key, look it
  up, compile the units that missed (in parallel, as before), publish them,
  link. `MARCH_ECHO_CC=1` prints `MARCH_OBJ_HIT: unit K of N <key>` for a hit
  and the clang command for a miss; `--timings` has a stamp
  `object-store(<hits>/<units>)`.
- One-unit builds do not use the store: `--release` and every `-O2` build,
  `--debug-info`, `--rc-trace`, `--compile-so` patches, WASM and JS, and small
  programs. Their clang command is the one they had.
- `--hot-reload` server builds are split and use the store.

## The key

BLAKE3 over length-prefixed fields (`Object_store.key`,
`Stage_backend.object_key_fields`):

| field | why |
|---|---|
| the unit's IR text, byte for byte, and its length | it is what clang compiles |
| the `march` executable's digest (`Cas.compiler_identity`) | the plan lists it; the IR text already covers what the compiler emitted |
| the C compiler command (`clang`, `zig cc -target ...`) | |
| BLAKE3 of its `--version` output | a toolchain upgrade |
| the file the command resolves to on `PATH`: real path, size, mtime | two builds of one version |
| `--target` and the LLVM triple, `--target-cpu` | |
| the optimisation level | |
| the sanitizer mode (`MARCH_SANITIZE`: none, address, thread) | review-focus item 1 |
| the `--hot-reload` prefix, `--compile-so`, `--rc-trace` | build modes; the last two never reach the store, listed anyway |
| the whole unit compile command, with its two paths replaced | a flag added to that command is in the key without a second edit |
| the input file name clang is given | clang writes it into the object (below) |
| `CCC_OVERRIDE_OPTIONS`, `MACOSX_DEPLOYMENT_TARGET`, `SDKROOT` | clang reads them |
| the working directory, only with `-g` (`--debug`) | debug information records it |

Not in the key, with the reason:

- **The runtime sources.** A unit's object does not include or depend on the C
  runtime; the link does, and the link is not cached here.
- **The other units.** Cross-unit references are symbols resolved at link
  time. An object is valid for its own IR text whatever the others hold.

Two cases take the uncached path instead of a key:

- **`--target-cpu native`.** The object depends on the CPU of the machine
  that compiled it, and a `HOME` can be shared between machines.
- **The C compiler cannot be identified** (`cc --version` fails), or `HOME`
  is unset or not writable.

### The input file name

clang records the input's base name in the object (the ELF `FILE` symbol). A
unit used to be compiled from `<file>.<pid>.u<k>.tmp.ll`, so two compiles of
the same IR differed in that name, and in nothing else (measured: same path,
byte-identical objects; another base name, one difference, the symbol). With
the store every unit is compiled from a file named `march_unit.ll` in a
private directory (a symbolic link to the IR file the build wrote), so equal
keys give equal bytes, and the verify switch can compare whole objects.

## Pinning, concurrency, damage

- **The linker never reads the store.** A hit is hard-linked to the build's
  own object path (`<file>.<pid>.u<k>.tmp.o`, the name the link line already
  used), or copied from one open descriptor when the store is on another
  filesystem. A trim in another process can remove the store's name for the
  object; the build's name keeps the bytes. The build removes its names at
  exit, on success, failure, `SIGINT` and `SIGTERM`.
- **A lookup that loses to a trim** is a miss: the unit is compiled.
- **A compiled unit is pinned before it is published**, from the build's
  private file, so nothing can take it away between the two.
- **Two builds of one unit at once** each compile into their own directory and
  rename into place. `rename` is atomic and the bytes are the same.
- **A stored object is checked against its checksum on every hit.** A wrong or
  missing checksum removes the entry and the unit is compiled. A truncated
  object is never linked.
- **A failed unit compile stores nothing** from that build, and leaves no
  directory behind.

## Switches

| switch | effect |
|---|---|
| `MARCH_NO_OBJECT_STORE=1` | compile every unit, from the old per-process file names |
| `MARCH_OBJECT_STORE_VERIFY=1` | on a hit, compile the unit anyway and require byte-identical objects; a difference is exit 1, naming the unit, with both objects kept as `<object>.verify-stored` and `.verify-rebuilt`. Bypasses the source-level and post-TIR binary caches, so the build always reaches the units |
| `MARCH_OBJECT_STORE_MAX_MB=<n>` | size limit, default 2048; `0` turns the automatic trim off |
| `MARCH_OBJECT_STORE_TEST_PAUSE=<path>` | test hook: pause after pinning until `<path>.go` exists |

## Size

`Object_store.trim` runs after a build that stored an object. Over the limit,
it removes the least recently used objects (a hit touches its entry) down to
four fifths of the limit, and removes build directories whose process is gone.
`forge clean --cas` and `--all` remove the whole store (it is per user, shared
by all projects).

## Tests

`test/test_object_store.ml`, group `object-store` of the `compiler` suite: 8
quick cases on the library with a stand-in for clang, 7 slow ones with the
real compiler.

| the plan's test | case |
|---|---|
| keys distinguish sanitizer, debug and target variants | "sanitizer, debug, target and hot-reload builds share no object": after a plain build, `MARCH_SANITIZE=1`, `MARCH_SANITIZE=thread`, `--debug`, `--target-cpu` and `--hot-reload` builds each compile every unit, and each is all hits on its own rebuild; `--debug` from another directory shares nothing. "key: every input changes it" for the function itself |
| RC tracing bypasses split reuse | same case: `--rc-trace` takes nothing from the store and stores nothing |
| two concurrent builds of one unit leave one valid object | four forked builders of one key (library); three compilers into one empty store, then a verifying build finds one valid object per unit |
| pause after pinning, trim from another process, then link and run | "trim between pinning and the link": the store is emptied while the compiler waits; the program links and prints the same |
| force eviction before pinning; retry and cleanup | "eviction before pinning": the entry disappears between the lookup and the pin; the unit is built again and nothing is left in `tmp/` |
| `MARCH_ECHO_CC` shows clang on one unit after a new-string and a new-function edit | "new-string and new-function edits compile one unit", under `provenance` and `module` |
| the determinism oracle, cold and warm split builds | `scripts/determinism-oracle.sh --split UNITS` (below) |

Also: a damaged object is rebuilt, not linked (library and compiler); the
verify switch passes on honest entries and fails when two entries' objects are
swapped (each a real object with a valid checksum, under the wrong key, which
is what a hole in the key would produce); a `--hot-reload` server linked from
stored objects has the manifest, symbols and output of the cold build, and
after an edit the manifest and output of a build without the store;
`forge clean --cas` removes the store; LRU order of the trim.

`test/test_units.ml`'s two failing-clang cases recognise the unit by the new
input path as well as the old one.

## The determinism oracle, extended

`scripts/determinism-oracle.sh --split UNITS` runs a real `--compile` with
`MARCH_UNITS=UNITS` under the oracle's four conditions (two `HOME`s, two
working directories, each cold then warm; the warm builds under
`MARCH_OBJECT_STORE_VERIFY=1`). It demands that every unit's IR text is the
same in all four, that a warm build finds every unit stored and each stored
object equal to a fresh compile, that the object keys are the same in both
`HOME`s and directories, and that the four binaries print the same.
`--split 4 --self-test` goes red (a perturbed stdlib in conditions 3 and 4).

## Validation (2026-12-25, 4-core Linux x86-64, clang 18, z3 4.8.12)

- **The verify switch over the corpus.** `scripts/units-oracle.sh --units "4
  module provenance"` twice in one work directory (so one `HOME`): the first
  pass fills the store, the second runs under `MARCH_OBJECT_STORE_VERIFY=1`,
  where every build compiles every unit and a stored object that is not
  byte-identical to the fresh one fails the build.
  - `bench/` (73 programs): 198 builds, 0 different from the one-unit build in
    either pass. Second pass: 184 split builds, 577 of 577 units found stored
    and byte-identical.
  - `test/native/[a-c]*` (104 programs): 294 builds, 0 different. Second
    pass: 293 split builds, 1,020 of 1,020 units stored and byte-identical.
  - A first pass over nearly the whole corpus with `--units 4` (stopped at
    612 of 629 programs to free the machine): 563 builds the same as one
    unit, 49 programs not buildable alone, 0 different.
- **`scripts/determinism-oracle.sh --split 4`**, small corpus: 35 programs,
  4 conditions, deterministic; 29 of them split, so 58 warm builds found every
  unit stored, with keys that are the same in both `HOME`s and directories,
  and each stored object equal to a fresh compile. `--split 4 --self-test` is
  red. CI's `determinism` job now runs both.
- **Two-node, hot reload.** The 19 scenarios whose `scenario.sh` builds a
  `--hot-reload` server or a `--compile-so` patch, with `MARCH_UNITS=8` on
  every node (the nodes are small; a forced count makes them split servers):
  19 of 19 pass from an empty store (163 objects stored), and 19 of 19 pass
  again under `MARCH_OBJECT_STORE_VERIFY=1` with the binary caches removed, so
  every server and every unchanged unit of a redeployed server is linked from
  stored objects that were just compared with a fresh compile (219 objects
  after it).
- **Tests.** Group `object-store`: 15 of 15. Group `units` (26 cases, the
  store on by default in all of them): 26 of 26.
- **Release IR.** A one-unit build never reaches the store, and no file of
  the emitter changed. `MARCH_ORACLE_FLAGS="--opt 2"
  scripts/ir-oracle.sh`, baseline from `main` at `f32cc846`, check on this
  tree: `IR IDENTICAL across 656 programs`. Proven red first: the same check
  with `MARCH_NO_INLINE_RC=1` in its environment changed 653 of the 656.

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

### Which partition should be the default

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

Filed as `specs/todos/2026-12-25-default-partition-for-the-object-store.md`.
This package does not change the default.

## Not done here

- **Emission is not skipped.** Every unit's IR is still written, because the
  key is the IR text. Skipping emission needs a key computed before emission
  (from the TIR hashes), which is a different and riskier key.
- **The default partition is unchanged.** See the measurements and
  `specs/todos/2026-12-25-default-partition-for-the-object-store.md`.
- **A `march` subcommand for the store** (stats, trim on demand). The trim is
  automatic; `forge clean --cas` or `rm -rf ~/.march/cas/objects-v1/` empties it.
