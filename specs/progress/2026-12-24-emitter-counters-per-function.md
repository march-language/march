# The emitter numbers per function, and a split build's text stops depending on the rest of the program (2026-12-24)

Package B2b of `specs/plans/2026-12-21-compiler-speed-parallel-plan.md`.
Measured with the unit-stability test (package M2,
`specs/progress/2026-12-24-unit-stability-test.md`).

The object store (package B5) keys a unit's object on the unit's IR text. An
edit to one function must leave the text of the other units alone. Before
this change a forgepm body edit that adds one call changed 201 of 235
per-module units. Now it changes 2: the unit the edit is in, and the shared
unit (which holds the hot-reload manifest and its hashes).

## What changed

Three things, all for dev builds only. A release build (`-O2` and up) emits
the bytes it emitted before.

### 1. Registers and labels restart in every function

`Llvm_ctx.fn_scope` brackets the emission of one LLVM function: the register
counter (`%ld4712`) and the label counter (`case_merge88`) start at 0 and get
their previous values back afterwards. It wraps `Llvm_toplevel.emit_fn_plain`
(every top-level function) and `Llvm_tco.emit_mutual_tco_group` (one scope for
the combined function and its wrappers).

It reads the switch package B2a added, `Tir_names.fn_local_counters`: off, it
is `f ()` and nothing else.

Why this is sound:

- A register or label is only visible inside its function, so numbers may
  repeat between functions.
- Every numbered **global** comes from another counter, `str_ctr`
  (`@.str7`, `@.strcell8`, `@.recshape9`, `@.ctordesc10`, `@.authcell11`), or
  from a name (`@f$static_clo`, `@.calltags.<type>`). `str_ctr` is not reset.
- The helpers emitted in the middle of a function (`__march_eq_*`,
  `__march_ifdispatch$*`, `$clo_wrap`) already had counters of their own.

### 2. String constants and the other numbered globals number per unit

Nothing to change in the emitter: `Llvm_ctx.unit_ctx` (package B1) gives each
unit its own `str_ctr`, and `MARCH_UNITS` (package B3) emits each unit through
its own context. A one-unit build numbers them over the program, as before.

Inside a unit they are still one sequence, so a new string literal renumbers
the later constants of the same unit. That does not cost the object store
anything (the unit has changed anyway), and it is why the M2 test's
"functions changed" count stays above 1 for the `string` recipe.

### 3. What still crossed unit boundaries on forgepm

The M2 counts on forgepm showed that the emitter's counters were not what
made 201 units change. Two other things were, and both are fixed here.

**A `--hot-reload` build numbered the TIR passes' names over the whole
program.** B2a left the switch off for hot-reload builds, because at the time
they never split. They do now (plan decision 4), and forgepm always builds
that way. `fn_local_counters_requested` (`bin/main.ml`) now says yes for a
`--hot-reload` server build below `-O2`.

- A hot-reload slot's hashes are computed from alpha-normalised TIR
  (`March_cas.Serialize`), so they do not see the numbering:
  `--dump-impl-hashes` for `examples/topology_app` under `--hot-reload` is
  byte-identical with `MARCH_FN_LOCAL_COUNTERS=0` and `=1` (3 116 symbols).
- A `--compile-so` patch keeps the old numbering. `forge` builds a patch at
  the default level and loads it into a server built at any level (a release
  server is `-O2`), so the patch has one numbering whatever the server has.
  One name differs between the two numberings: a fused NativeArray callback
  (`$nafuse_lam5` against `$nafuse_lam2_<host>`, B2a). A patch for a dev-built
  server can therefore carry such a callback under a name the server does not
  have; it is then a new function for that deploy, which a hot deploy
  supports (`two-node` `hot_new_slot`). Before B2a's numbering the same name
  already moved whenever an earlier function gained or lost a fusion.

**Hot-reload slot ids were immediates in every call site.** Ids are dense in
sorted-name order, so one new function shifts every id after it: on forgepm
62 of 235 units changed for one added function, each only in lines like
`call ptr @march_dispatch_enter_unit(i32 1412, ...)`. In a split build
(`Llvm_ctx.multi_unit`) a call site now loads the id from a hidden constant,
`@<fn>$hr_slot`, which the shared unit defines (`Llvm_units.emit`) and each
other unit declares `external hidden constant i32`. The value is the same;
the name does not move. A one-unit build keeps the immediate, and a patch
keeps its by-name cells.

## Unit stability, before and after

`examples/topology_app`, `MARCH_UNITS=module` (the M2 test's pins; units
changed, functions changed):

| build | recipe | before | after |
|---|---|---|---|
| dev (49 units) | `body` | 2, 13 | 2, 9 |
| dev | `string` | 2, 12 | 2, 9 |
| dev | `fn` | 1, 4 | 1, 4 |
| `--hot-reload` (50 units) | `body` | 2, 10 | 2, 6 |
| `--hot-reload` | `string` | 21, 309 | 2, 12 |
| `--hot-reload` | `fn` | 3, 35 | 2, 14 |

forgepm `3775d56` through `forge build` (so `--hot-reload Forgepm`), edits in
`lib/forgepm/packages/name_policy.march`. Units changed, with functions
changed in brackets:

| `MARCH_UNITS` | edit | before | after |
|---|---|---|---|
| `4` | new literal | 1 of 4 (728) | 1 of 4 (619) |
| `4` | new `String.trim` call | 4 of 4 (2 560) | 1 of 4 (1) |
| `4` | new function | 4 of 4 (1 344) | 1 of 4 (3) |
| `8` | new literal | 1 of 8 (167) | 1 of 8 (117) |
| `8` | new `String.trim` call | 8 of 8 (2 346) | 1 of 8 (1) |
| `8` | new function | 7 of 8 (932) | 1 of 8 (3) |
| `module` | new literal | 2 of 235 (3) | 2 of 235 (2) |
| `module` | new `String.trim` call | 201 of 235 (2 254) | 2 of 235 (1) |
| `module` | new function | 62 of 235 (833) | 2 of 235 (3) |

What is left:

- With `module`, 2 units: the edited file's unit and the shared unit. The
  shared unit changes on every edit: it holds the hot-reload manifest, the
  slot hash strings and the slot-id constants. Its functions are not the
  large part of it, but it is one object the store will always rebuild.
- With `4` and `8` all three edits happen to land in the first (shared) unit.
- The new literal changes 117 to 619 functions inside its unit: string
  constants number per unit.
- In the dev `topology_app` build, 2 units and not 1, because the generated
  `main` and the session glue it calls are in the first unit and inline the
  edited code.

Not looked at: a type edit. Type ids, constructor tags and record shapes are
program-wide, and nothing here changes them.

## Guards

x86-64 Linux, 4 cores, clang 18, z3 4.16.0.

**Release gate.** `scripts/ir-oracle.sh` emits with no `--opt`, which since
package Q1 is the dev level, so on its own it now compares dev IR, which this
change moves on purpose. It gained `MARCH_ORACLE_FLAGS` (extra compiler flags
for every emit; the manifest's first line records them, and a check against a
baseline with other flags is refused), and `scripts/oracle-base.sh` keys its
cache on it.

- `MARCH_ORACLE_FLAGS="--opt 2" scripts/oracle-base.sh ir` against the
  merge-base `fb6018e2`: **IR identical across 656 programs** (8 skipped).
- Proven red: with `fn_scope` made to reset the counters whatever the switch
  says, the same command reports 1 286 differing manifest lines (643 of the
  656 programs).

**Unit stability** (`test/test_unit_stability.ml`): passes with the pins
above. Proven red in M2.

**Suites** (`scripts/run-tests.sh compiler eval codegen stdlib stdlib_march
test_jit test_reports captures errors`, `MARCH_TEST_PROCS=4`): all pass. One
`stdlib` case (`MARCH_SANITIZE binary exits`) first failed for want of
clang's sanitizer headers in the container and passed once they were
installed. Not run: the five LSP suites (`linol` is not installed in the
container's switch) and `refinecheck` (nothing here reaches it).

**IR validity.** `llvm_ir_validity_gate` (suite `codegen`) passes: it runs
`llvm-as` over the corpus as a default build, which is the dev numbering.

**Determinism.** `scripts/determinism-oracle.sh --corpus small`:
deterministic across 35 programs and 4 conditions, with the switch unset and
with `MARCH_UNITS=4`.

**Hot deploys.** `scripts/two-node.sh`, 18 scenarios (the eleven hot-deploy
ones, `hot_new_slot` included, and `protocol_evolve`,
`protocol_expand_contract`, `drain_hard`, `hosted`, `fan`, `restart`,
`control_artifact_digest`): 18 of 18 pass with `MARCH_UNITS` unset and 18 of
18 with `MARCH_UNITS=4`. Their servers are dev builds, so they now run
per-function numbering against patches that keep the old one, and with 4
units they read slot ids from the shared constants.

**Timings.** This change does the same work in the same order; it is not
expected to move compile time. The forgepm numbers are with the next change
(parallel emission), measured against the same base.

## Left

- `specs/todos/2026-12-24-shared-unit-changes-on-every-edit.md`.
- `Html_dps` names: `specs/todos/2026-12-21-html-dps-names-are-process-wide.md`.
