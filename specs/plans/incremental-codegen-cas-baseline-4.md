# Compile-time baseline 4 and the backend object cache prototype, 2026-12-02

Step P0 of `specs/plans/backend-object-cache-plan.md`. It answers the questions P0 asked, and goes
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
