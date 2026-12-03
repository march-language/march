# Compile-time baseline 4 and the backend object cache prototype, 2026-12-02

Step P0 of the backend object cache plan (since retargeted as `specs/plans/precompiled-stdlib-plan.md`; P1/P2 below are its S2/S3). It answers the questions P0 asked, and goes
one step further: a throw-away prototype that splits a real program's `.ll` into a stdlib unit and
a user unit, compiles them separately, links and runs the result. The prototype scripts are in
`specs/plans/backend-object-cache-prototype/` (see its README). Don't edit these numbers in place;
re-run and write a new dated file.

## Conditions

- **Date:** 2026-12-02.
- **Machine:** a cloud container, 4 vCPU Intel Xeon @ 2.30 GHz, 15 GB, Ubuntu 24.04, Ubuntu clang
  18.1.3. This is a **different and slower machine** than baselines 1–3 (Apple M3 Max). Compare
  shares and ratios with them, not seconds.
- **Compiler:** `03741ee8` (branch `claude/charming-cori-mg74b0`, which changes no compiler source;
  `main` at `69902fb8`). OCaml 5.5.1.
- **Corpus:** `examples/topology_app`, staged and compiled as `scripts/compile-time-bench.sh` does
  (`--topology .forge/topology.json`). Leaf edit = the `{ factor: N }` literal.
- **Rows:** `bench/results/2026-12-02-compile-time-x86_64-opt0.tsv`, `…-opt2.tsv`.

## 1. Where the time goes (harness, median of 3)

| topology | `--opt 0` | `--opt 2` |
|---|---|---|
| leaf edit, wall | 11.8 s | 33.1 s |
| front end | 1.7 s | 1.6 s |
| whole-program TIR | 3.7 s | 3.6 s |
| back end (`llvm-emit` + `clang`) | 6.2 s (52%) | 27.6 s (83%) |
| comment edit (post-TIR hit) | 5.8 s | 5.7 s |
| warm, no change | 0.13 s | 0.12 s |

**Emit vs clang, the number P0 was for** (three stamped leaf edits each):

| | `--opt 0` | `--opt 2` |
|---|---|---|
| `llvm-emit` | 1.8–1.9 s | 1.9–2.0 s |
| `clang` | 4.0–4.4 s | 25–27.6 s |
| of which `clang -c` on the program's `.ll` | 4.28 s | 26.84 s |
| of which the link | 0.14 s | (same link) |

At `--opt 0` clang is **two thirds of the back end**, not one third as the plan feared. Linking
is negligible, so clang time is all compiling the one 23 MB, 520 000-line `.ll`.

## 2. How the program splits

The prototype classifies each of the 3 141 functions defined in the `.ll` using
`--dump-provenance` plus name rules (plan §3 P2's classifier):

| unit | functions | function-body bytes |
|---|---|---|
| stdlib | 2 981 | 20.9 MB |
| user (incl. 4 shared: `march_main`, `march_text_end`, …) | 153 | 0.9 MB |
| internal helpers, copied into both | 7 | 5 KB |

Classification gaps found (each affects hit rate, not correctness):

- **Drop glue and actor glue record no provenance.** `__drop$<ty>` (304), `$clodrop$…` (660) and
  `<Mod>__<Actor>_dispatch/inspect/…` (64) have no span and no host. The prototype classifies them
  by name (type in the name, `$<n>_<HostMod>_…` host suffix, module prefix). P2 should record
  provenance for them in Drop and in actor lowering instead.
- **~3 200 lowered functions have no span** (`Yaml.yaml_str_escape`, `Actor.Theory.*`, …). None of
  them reach the `.ll` in topology (they are dead), but it is a gap in provenance seeding.
- Perceus owned clones (`…$own0`), HOF specialisations on user lambdas and a few stdlib actor
  lambdas with no host end up in the user unit, as the plan's rule intends.

## 3. Payoff if the stdlib object is a cache hit

`clang -c` per unit, on the leaf-edit build:

| | whole `.ll` | stdlib unit | user unit |
|---|---|---|---|
| `-O0` | 4.28 s | 3.63 s | **0.27 s** |
| `-O2` | 26.84 s | 25.49 s | **1.21 s** |

So on a stdlib hit, the topology leaf edit would drop from ~11.8 s to ~7.8 s at `--opt 0`, and
from ~33 s to ~7.5 s at `--opt 2`. What remains is front end, whole-program TIR and emission.

## 4. Does the split link and run?

Yes, after one fix. Compiling the two units and linking them with the compiler's own link
command failed only on duplicate external capability markers (`__march_cap_*`,
`__march_capfrom_*`, `__march_capdecl_*`; 72 symbols). With external global definitions turned
into declarations in the stdlib unit, the pair links, and its output is byte-identical to the
monolithic binary on: topology (`--opt 0`), `bench/tree_transform`, `bench/list_ops`,
`bench/binary_trees` (`--opt 2`), a stdlib-heavy Map/Sort micro-benchmark (`--opt 2`), and a test
program that shows user atoms through stdlib code and panics inside a stdlib function (the
backtrace and `:atom` names are right).

**Caveat:** the prototype emits the whole program once and splits the text, so each unit carries
the **whole program's** atom table, function table and drop registrations. That is why atoms and
backtraces work here. The real design (P1) emits each unit on its own, and must move those tables
into the shared unit or register one per unit, as the plan says. The prototype does not test that.

## 5. Is the stdlib unit's text stable under user edits?

Each scenario edits topology's user code once, from the same base, then compares the stdlib unit
with the base build's. "Real" = still different after renaming locals and block labels per
function and renumbering `@.strN`-style globals, i.e. after the per-unit / per-function counters
P1 would introduce.

| edit | stdlib unit identical? | functions changed | real changes | cause of real changes |
|---|---|---|---|---|
| leaf literal | **yes** | 0 | 0 | |
| new string literal | no | 1 838 | **0** | `@.strN` numbering |
| new user function | no | 561 | **0** | inliner `_i<n>` names |
| new atom shown | no | 2 020 | **0** | numbering; atom/fn tables (+4 table fns) |
| new lambda to `List.map` at an existing type | no | 2 801 | **1** + 1 new member | `Single_use_inline`: a `List.map` helper stopped being inlined into `NodeQueue__Writer_inspect` once it had a second caller |
| new stdlib specialisation (`List.map` at Float) | no | 2 296 | **1** + 3 new members | new specs; drop registration |
| user type named like a stdlib type (`MemberStatus`) | no | 25 (+87 renamed away) | **25** | collision set: tags and qualified names |

What this says:

- **Byte-for-byte, only the leaf edit hits today.** Program-wide counters reach the text
  everywhere: emitter SSA names, block labels (`case_br<N>`, `sched_yield<N>`, `tco_cont<N>`),
  `@.str<N>`, and TIR temporaries (the inliner's `_i<N>`, Drop's `$df<N>`). These don't change
  machine code but do change the key. **P1 must make all of them per-function or per-unit**, or
  the IR-text key misses on almost every edit.
- With that done, the string, new-function and atom edits would hit too. The lambda,
  new-specialisation and collision edits would still miss, for the reasons the source check
  predicted (`Single_use_inline`, membership, collision set). All of them are misses, never
  wrong objects, because the key is the IR text.
- New specialisations change the stdlib unit's membership. Splitting stdlib into a few
  buckets (by module) would confine such a miss to one bucket. That's a P3 option.

## 6. Does splitting cost speed at `--opt 2`?

Monolithic vs split binaries, same IR:

| program | monolithic | split |
|---|---|---|
| Map/Sort micro-benchmark (144 stdlib fns in the stdlib unit), median of 11 | 2.12 s | 2.13 s |
| `bench/tree_transform`, median of 5 (noisy) | 1.40 s | 1.08 s |
| `bench/list_ops`, `bench/binary_trees` | 0.04 / 0.05 s | 0.04 / 0.05 s |

No measurable loss. Two reasons: TIR-level specialisation and inlining already ran, and stdlib
code that touches user lambdas or user types lands in the user unit. The three bench programs keep
only 1–2 functions in the stdlib unit after specialisation, so they test little. **This is not the
plan's B5 gate** (5× medians on `fib`, `tree_transform`, `list_ops`, `binary_trees`); it only says
the loss isn't obviously large.

## 7. Emission profile

`perf` over the `llvm-emit` window (OCaml frames don't unwind without frame pointers, so this is
self time only):

- ~20% is GC (`do_some_marking`, `pool_sweep`, `oldify_one`). With `OCAMLRUNPARAM=o=200` the whole
  compile reaches the end of emission ~0.6 s sooner (6.9 → 6.3 s, two runs each), at a peak RSS
  cost of 659 → 768 MB.
- **7.4% is one function, `Llvm_toplevel.buffer_contains`.** `emit_atom_show_table`
  (`llvm_toplevel.ml:724-741`) checks whether the module calls the atom table with up to three
  substring scans over the whole 21.6 MB buffer, each preceded by a full `Buffer.contents` copy.
  Timed with a scratch probe: **0.20 s per compile** when the program never uses atoms (all three
  scans fail). Filed as `specs/todos/2026-12-02-atom-table-reference-scan.md`.

## 8. What changes in the plan

- P2's IR-text key is confirmed as worth building: the stdlib object is 85–95% of clang time, and
  hits are achievable.
- P1 gains a hard requirement: no program-wide counter may reach a unit's text (§5).
- P4 (skip emitting the stdlib unit) is lower priority: emission is ~1.9 s, and 0.2 s of that is
  the atom scan.
- `--opt 2` splitting looks cheaper than feared (§6). The B5 gate still decides.

## 9. How much of the front end and TIR time is stdlib work

Measured afterwards on the same machine, at `--opt 0`, with the pinned z3 (4.16.0) on `MARCH_Z3`
so the refinement checker runs as it does for users. Scratch probes (extra `--timings` stamps,
and a per-function TIR node count written at every pipeline snapshot) were added for the
measurement and then removed; nothing is committed.

### Front end: ~1.4 s per warm leaf edit

| step | time | whose work |
|---|---|---|
| parse, desugar, resolve imports (user file) | ~0.005 s | user |
| `stdlib-load` (cached parsed stdlib) | ~0.08 s | stdlib |
| loading the cached stdlib typecheck env (`get_stdlib_tc_env`) | 0.35–0.43 s | stdlib; 0.07–0.1 s of it is the cache key: `Marshal` + MD5 of the whole stdlib AST |
| typechecking the user module against that env | ~0.2 s | user |
| refinement check (`Refine_check`, stdlib bodies already skipped) | ~0.7 s | **fixed per compile**: a 6-line hello program also takes 0.65–0.73 s |
| division/overflow safety, panic surface, cap inference | ~0.08 s | walks stdlib and user declarations |

When the stdlib env cache misses (any compiler rebuild), typechecking the stdlib from scratch costs
**2.7 s** once.

### Whole-program TIR: ~5.0 s

Each pass's time is the median over five warm runs. Its split is the stdlib/user share of TIR
nodes in the pass's input. That is a proportional estimate, not a measurement of where each
pass spends its time.

| pass window | time | user | stdlib, not specialised | stdlib generics specialised here |
|---|---|---|---|---|
| lower | 0.50 s | 16% | 84% (incl. generic bodies before mono) | — |
| TRMC + DCE + mono | 0.28 s | 16% | 84% | — |
| fusion, defun | 0.07 s | 4% | 60% | 36% |
| HOF spec … Perceus | 0.56 s | 3% | 51% | 46% |
| drop, escape | 0.19 s | 5–6% | ~50% | ~44% |
| **`Opt.run` (TIR optimiser) + DCE** | **2.28 s** | 5% | 53% | 42% |
| alloc-contract, cas-hash | 1.16 s | 5% | 61% | 34% |
| **total** | **5.0 s** | **0.3 s** | **3.0 s** | **1.7 s** |

The TIR optimiser runs at every `--opt` level (`opt_enabled` is on unless `--no-opt`); `--opt`
only changes clang's level. On topology it is the largest single TIR cost (1.7–2.1 s; DCE after it
is ~0.05 s).

### Totals for the topology leaf edit (front end + TIR, ~6.4 s)

| | time | share |
|---|---|---|
| user code | ~0.5 s | ~8% |
| stdlib, not specialised (could in principle be done once) | ~3.5 s | ~55% |
| stdlib generics specialised for this program | ~1.7 s | ~27% |
| fixed per compile (refinement setup) | ~0.7 s | ~11% |

Read with §3: of the whole 11.8 s edit, user code accounts for roughly 1 s (front end, TIR, and
the 0.27 s user-unit clang). The rest is stdlib work or fixed cost.

## 10. Measurements for the plan review (same day, later)

Taken while reviewing `specs/plans/precompiled-stdlib-plan.md`.

**Machine drift.** The harness re-run with z3 on (`bench/results/2026-12-02-compile-time-x86_64-opt0-z3.tsv`)
gave 15.4 s for the topology leaf edit that took 11.8 s in §1: front end 1.5 s (10%), TIR 4.9 s
(32%), back end 8.0 s (52%). Every bucket was ~30% slower than in the morning, on a cloud VM
with nothing else of ours running. **Quote shares from this file, not seconds.** (The front end is
*faster* with z3: without a healthy solver the refinement pass walks stdlib bodies too.)

**What a stdlib-only compile would already contain**
(`backend-object-cache-prototype/core_closure.py`: the functions statically reachable from
monomorphic stdlib functions in topology's `.ll`, with closure drop glue attached to its closure):

| | functions | IR | share |
|---|---|---|---|
| monomorphic stdlib functions | 1 099 | 10.9 MB | 49.9% |
| specialisations and glue the stdlib itself demands | 1 693 | 9.0 MB | 41.5% |
| reached from stdlib but classified user (owned clones, hostless lambdas) | 72 | 0.4 MB | 1.8% |
| stdlib-derived, demanded only by user code | 189 | 0.9 MB | 4.3% |
| user and shared | 88 | 0.5 MB | 2.5% |

So **93% of the IR is program-independent in principle**, not the 52% that §9's
"not specialised" row suggests: most specialisations (`Map.get` at `ClusterNode`'s record types,
and so on) are demanded by stdlib code, not by the user.

**The JIT's whole-stdlib prelude as a cost reference** (`march --jit`, fresh `HOME`):
- The prelude is the whole stdlib in one module: **45.8 MB of IR** (it runs fewer passes than
  the AOT pipeline: no Fusion, Hof_spec, Opt or unboxing).
- First run 39 s (lower + passes + emit + an `-O0` session build); the detached `-O1` build
  finished about a minute after start.
- With the prelude cached: a hello program runs in **2.5 s** end to end; the Map/Sort program in
  7.4 s (its own run time is ~5 s in JIT mode against 2.1 s compiled at `--opt 2`).
- `--jit` does not support actor programs (topology falls back to the interpreter).

**Stdlib module graph** (qualified references between `stdlib/*.march`, comments and strings
stripped): 141 files, **no dependency cycles**; the median file depends on 2 others, the largest
transitive set is `topology` with 45. Every module also uses the prelude implicitly, and the
prelude references `Authority`.

## 11. The `forge test` loop

`forge test` compiles `lib/` and every test file into one test-runner binary with
`march --compile --test --opt 0` and runs it (`forge/lib/cmd_test.ml`). Measured on the largest
maintained test file that compiles in that mode, `test/stdlib/test_dataframe.march` (1 263 lines,
85 tests, 8.5 MB of IR), with z3 on:

| | |
|---|---|
| compile after editing one test (four runs) | 5.6–7.2 s |
| running all 85 tests | ~0 s |
| split (one stamped run, 7.18 s) | front end 2.1 s (29%), TIR 2.05 s (28%), emit 0.8 s (11%), clang 2.2 s (31%) |
| `clang -c -O0`: whole / stdlib part / user part | 1.77 s / 1.60 s / 0.41 s |
| stdlib part, functions and IR | 957 functions, 6.6 MB (82% of IR) |

Stability of the stdlib part (prototype split, `why_diff.py`):
- **Renaming a test:** no function changed. The only differences are the test-name constant and a
  failure-message string that embeds the file name, both of which belong in the shared unit.
- **Adding a test:** 894 functions changed, all by renumbering only (0 real changes).

Not measured: `test/stdlib/test_cluster_node.march` (1 435 lines) is rejected under
`--compile --test` (`List(CnEffect)` and `Result(WireMsg, String)` have no `Eq` impl for
`assert ... == ...`); the suite runs it through the interpreter. `examples/bastion_tests` does
not compile either: it depends on a Bastion framework that isn't in the repo, and one file refers to
a module that no longer exists.

## 12. forgepm, a real application

`ForgePM/forgepm` at `f0ac6ac` (the forge.pm package registry): 22 000 lines in `lib/` (84 files)
plus `config/` and 60 test files, with four dependencies: bastion 0.5.0 (24 000 lines),
depot 0.4.0 (25 000), conduit 0.2.0 (12 000) and march_doc (git). Built from a scratch copy whose
manifests point at local checkouts of those tags: forge's registry client resolves `forgepm.org`
itself, outside this container's HTTPS proxy, so `forge deps` can't run here. Same machine, z3 on,
`--opt 0` as `forge build` uses.

### What `forge build` does

Two compiler calls: `march check` over all 84 files in `lib/`, then `march --compile` of the
entry, with all four dependencies and the project's directories on `MARCH_LIB_PATH`.

| | time | peak RSS |
|---|---|---|
| cold `forge build` | 144 s | 2.6 GB |
| `forge build`, nothing changed | **120 s** (check 119.7 s, compile 0.2 s cache hit) | |
| the compile step after a one-line edit | 26–27 s | 650 MB |
| so `forge build` after a one-line edit | **~150 s** | |

### `march check`: 125 s, of which 104 s is import resolution

Scratch stamps inside `run_check_cmd` (removed afterwards):

| | 1 file | all 84 files |
|---|---|---|
| parse, resolve imports, link | 0.95 s | **104.0 s** |
| typecheck | 9.7 s | 12.5 s |
| `check_contracts` (lowers and runs the TIR pipeline) | 4.7 s | 6.2 s |
| `Cap_static.check_program` (lowers and runs it again) | 2.0 s | 2.5 s |
| total | 17.3 s | 125.2 s |

Check time scales as about 17 s plus 1.2 s per file (10 files: 29 s, 30: 54 s). The cause is
described in the code (`bin/main.ml`, `run_check_cmd`): each file's `resolve_imports` call
auto-discovers and parses the whole library search path again, and the copies are only
deduplicated afterwards, so forgepm and all its dependencies are parsed 84 times.

**Why a no-change build pays it:** forge's check cache (`check_all`,
`forge/lib/cmd_build.ml:787-818`) writes its marker only when the check reports zero errors **and
zero warnings**. forgepm's check prints 14 warnings (unverified-refinement hints), so the marker is
never written.

### The compile step: 26–27 s per edit

| stage | time |
|---|---|
| resolve imports, stdlib load | ~0.9 s |
| typecheck stdlib + dependencies + app, from scratch | ~10.6 s |
| refinement check | ~1.6 s |
| lower … opt, hashing | ~6 s |
| LLVM emission (27.5 MB of IR) | ~2.1–2.3 s |
| clang | ~6.7–6.9 s |

**The stdlib typecheck cache is off for this program.** Library modules share names with stdlib
modules: `Forge` (forge task modules in bastion, conduit and forgepm), `Html`, `Test` and `Crypto`
(bastion), `Parser` (march_doc) and `Config` (forgepm's `config/`). Any such shadowing makes the
driver drop the cached stdlib environment and typecheck everything from scratch
(`no_shadowing`, `bin/main.ml`). Every app with forge tasks, or using Bastion, is affected.

### Where the emitted code comes from

By provenance span, following host and derivation chains (function-body bytes):

| origin | share |
|---|---|
| forgepm (34%: 25% own functions, 9% generics specialised for it) | 33.7% |
| stdlib (15% generics specialised, 13% monomorphic, 3% matched by name) | 30.1% |
| conduit | 14.9% |
| march_doc | 6.6% |
| bastion | 6.4% |
| depot | 3.0% |
| unattributed glue | 5.1% |

Unlike topology (93% stdlib), the stdlib is under a third of this application. The dependencies
are another third, and they don't change between edits either.

### Side findings

- A `forge deps` run that failed to reach the registry still rewrote `forge.lock`, dropping the
  three registry packages and the `[toolchain]` pin (restored by hand).
- forgepm commits `.forge/check-cache/*.clean` markers to git.

## 13. Correction to §12: what stdlib shadowing costs

§12 attributed forgepm's whole ~10.6 s typecheck to shadowing. A scratch build that forces the
cached stdlib environment on (unsound; for timing only) measured it separately: typecheck from
scratch 11.4 s and 8.9 s, against 6.5–7.1 s plus a 0.3 s cache load with the cache. So shadowing
costs **2–4.5 s per compile**; the other ~6.5 s is typechecking forgepm and its dependencies, which
happens either way. The stripped stdlib modules in the compile are `Crypto`, `Html`, `Test`,
`Parser`, `Config`; `Forge` is not stripped there (the task modules are pruned) but is under
`march check`. Details and the `Crypto` hazard:
`specs/todos/2026-12-02-stdlib-shadowing-disables-typecheck-cache.md`.

## 14. forgepm after the first fixes (re-measured, same day)

Changes since §12:
- **March #1390** (`ac317d9a`): `march check` caches per-file parse and desugar results in the
  resolver (the plan in `specs/plans/2026-12-02-march-check-resolver-cache-plan.md`).
- **forgepm `a7f7895`** (#46, #47): bastion 0.7.0, which renames `Crypto` and `Test` to
  `Bastion.Crypto` and `Bastion.Test`; forgepm's `Config` becomes `Forgepm.Config`; march_doc's
  `Parser` becomes `MarchDoc.Parser`. The only remaining stdlib name clash is the `Forge` task
  modules, which the compile prunes and `march check` still sees.

Three configurations, run back to back in this session (each in its own copy and `HOME`,
`--opt 0`, z3 on), so they share the machine's drift:
- **old / old**: compiler `69902fb8`, forgepm `f0ac6ac` (the §12 setup);
- **old / new**: compiler `69902fb8`, forgepm `a7f7895`;
- **#1390 / new**: compiler `69902fb8` plus `ac317d9a` only, forgepm `a7f7895`.

Current `main` (`97981e8c`) could not be used: ocap phase 8c-2 (#1388, `e4a6618b`, "dependency
code gets the same signature errors, no warning period") rejects conduit 0.2.0, bastion 0.7.0 and
forgepm's own handlers (`` `conn` of `Conn.send_resp` takes a `Conn` that captures nothing, but … ``).

`forge build` wall time, and its two compiler calls (check, then compile):

| | old / old | old / new | #1390 / new |
|---|---|---|---|
| cold | 125.2 s (97.5 + 27.7) | 138.3 s (109.0 + 29.3) | **52.0 s** (20.8 + 31.2) |
| nothing changed | 94.5 s (94.3 + 0.1) | 104.0 s (103.7 + 0.2) | **18.1 s** (17.9 + 0.1) |
| one-line edit, run 1 | 115.9 s (93.3 + 22.6) | 119.6 s (98.8 + 20.8) | **37.9 s** (15.7 + 22.2) |
| one-line edit, run 2 | 123.0 s (99.1 + 23.8) | 124.6 s (103.9 + 20.6) | **38.4 s** (16.7 + 21.7) |
| peak RSS | 2.5 GB | 2.5 GB | **0.75 GB** |

Reading it:
- **The check went from ~95–104 s to ~16–18 s**, and its peak memory from 2.5 GB to 0.75 GB. An
  edit-to-build round trip is ~3.1× faster; a no-change build ~5×.
- **The renames took ~2–3 s off the compile step** (22.6–23.8 s → 20.6–20.8 s, old compiler),
  in line with §13's 2–4.5 s estimate: the compile now uses the cached stdlib environment.
- **The renames alone didn't help the old check:** old / new spent ~5–10 s more in it than
  old / old (bastion 0.7.0 and the new forgepm are different code, and this machine drifts); the
  check was bound by import resolution either way. Not investigated further.
- **What's left per edit (~38 s):** the check (~16 s: typecheck, the two lowerings for contracts
  and capabilities, and a from-scratch stdlib because of `Forge`), then the compile (~22 s:
  ~6.5 s typecheck, ~6 s TIR, ~2 s emit, ~6 s clang). The check repeats work the compile does
  (`specs/todos/2026-12-02-forge-build-typechecks-twice.md`), and a no-change build still pays it
  because forge's check cache needs zero warnings
  (`specs/todos/2026-12-02-forge-check-cache-needs-zero-warnings.md`).

## 15. Measurements for the incremental-compiler plan review

**Per-module units are stable under body edits, given per-unit numbering.** forgepm (renamed
packages, compiler `69902fb8`), every emitted function grouped by the source file its provenance
leads to (`backend-object-cache-prototype/unit_stability.py`): 166–167 units, 3 504 functions.

| edit in `lib/forgepm/packages/name_policy.march` | units whose text changes | after per-unit renumbering |
|---|---|---|
| a literal inside `normalize` | 1 | 1 (the caller it is inlined into, `packages_handler`) |
| a new `String.trim` call inside `is_reserved` | **158** | **4** (the function stops being inlined: its own module gains it, three callers change) |

`name_policy` itself emits no functions in the base build: all three are inlined into callers.

**How global the compiler process is** (source counts): 171 `Sys.getenv` reads (96 distinct
variables); 149 `exit` calls in `bin/main.ml` and about 20 more inside passes; 169 module-level
tables or refs across `lib/tir`, `lib/typecheck` and `lib/desugar`; `Typecheck.env` has about 91
fields, 44 of them mutable, of which the LSP's `derive` resets 8. No domains or threads on the
compile path; z3 is a lazily spawned child process.

**Unannotated public functions** (regex count over `fn name(...) ... do`): forgepm 91%, depot 96%,
march_doc 43%, bastion 33%, stdlib 32%, conduit 3%. Their types are inferred, and today a call
site in a module checked earlier can fix them (`typecheck.ml:13247-13255`).

**How fast work lands in this repo** (GitHub, 2026-11-03 to 2026-12-02): 295 merged PRs, about 10
a day; median 3.0 h from open to merge (p75 6 h, p90 13 h). The ocap project: 22 PRs over about
three weeks, its large phases 12–96 h from open to merge. March #1390: plan committed 15:07, PR
merged 20:33 the same day, against a 2½-day estimate. CI is about an hour per run.

## 16. forgepm after forge's own two fixes (same day, later)

The two `forge build` overheads §14 left (`specs/progress/2026-12-02-forge-check-cache-needs-zero-warnings.md`,
`specs/progress/2026-12-02-forge-build-typechecks-twice.md`):
- **A (March #1395):** the check cache keeps a passing check that has warnings and replays them;
  its key also hashes the library path's sources.
- **B:** an app's orphan check runs alongside the compile instead of before it. The one-process
  design (`--compile` typechecking the orphans) was rejected: check and compile are different
  front ends, so the orphans' diagnostics would change.

Same setup as §14: forgepm `a7f7895` in a scratch copy with the four dependencies at their locked
tags by path, compiler `69902fb8` plus `ac317d9a` (current `main` and `3bd5c27a`'s first parent
both reject forgepm under ocap phase 8c), z3 on, `--opt 0`. A logging `march` first on `PATH`
timed each compiler call. Each table's columns ran interleaved in one session; the machine was at
load average ~30-90 from other sessions, so compare within a table, not across.

**A, no-change build** (forge at `main` vs A):

| | before | after |
|---|---|---|
| run 1 | 52.96 s (check 51.5, compile 0.84) | 0.69 s (compile 0.22) |
| run 2 | 22.13 s (check 21.3, compile 0.26) | 0.51 s (compile 0.19) |

**B, one-line edit and no-change build** (forge at `main` vs B, load ~30-40):

| | before | after |
|---|---|---|
| edit, run 1 | 27.89 s (check 16.1, compile 11.2) | 16.98 s (check 16.4, compile 11.2) |
| edit, run 2 | 27.63 s (check 15.7, compile 11.4) | 17.38 s (check 16.9, compile 12.0) |
| edit, run 3 | 27.15 s (check 15.6, compile 11.0) | 17.39 s (check 16.9, compile 11.7) |
| nothing changed | 16.27 / 16.88 s | 17.48 / 16.63 s |

Reading it:
- **A takes a no-change build from the check's cost to the compile's cache hit plus ~0.3 s of
  forge** (the key's lib-path hashing is 39-54 ms of that, over 610 files).
- **B takes an edit's build from check + compile to the longer of the two**, here the check
  (~16.5 s); the compile (~11 s in this session, against ~22 s in §14's) runs underneath it. Peak
  memory is the two processes' sum.
- **Together**, an edit costs about the check and a no-change build about half a second. What is
  left per edit is the check itself: typecheck plus the two lowerings for contracts and
  capabilities, repeating front-end work the compile also does.

## 17. forgepm with both forge fixes merged (2026-12-03)

§16 timed A and B each against the `main` of its day, at load average ~30-90. This re-times them
together: forge built from `main` at `55da69dff` (both #1395 and #1398 merged) against forge built
before either. Same setup otherwise (forgepm `a7f7895`, compiler `69902fb8` plus `ac317d9a`, z3 on,
`--opt 0`, the logging `march`). The two forges ran interleaved in one session at load average
~4-8, so these numbers are steadier than §16's.

| | before both | `main` (A + B) |
|---|---|---|
| one-line edit, run 1 | 20.73 s (check 11.6, compile 8.4) | 12.83 s (check 12.3, compile 8.9) |
| one-line edit, run 2 | 21.01 s (check 11.9, compile 8.6) | 12.93 s (check 12.4, compile 8.9) |
| one-line edit, run 3 | 21.26 s (check 12.1, compile 8.7) | 12.88 s (check 12.4, compile 8.9) |
| nothing changed | 12.80 / 12.63 s (check ~12.1, compile 0.14) | 0.35 / 0.34 s (compile 0.12) |

Reading it:
- **An edit costs the check alone**: ~12.9 s against ~21 s, the compile running underneath it.
  Running alongside the compile costs the check about 0.3-0.5 s.
- **A no-change build is forge's overhead plus the compile's cache hit**, ~0.35 s against ~12.7 s.
- The next per-edit cost is still the check itself, as §16 says.
