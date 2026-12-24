# Split builds are the default for dev builds (2026-12-24)

Follows `specs/progress/2026-12-23-march-units-split.md` (the split) and
`specs/progress/2026-12-23-march-units-parallel-clang.md` (parallel `clang -c`);
plan `specs/plans/2026-12-21-compiler-speed-parallel-plan.md` §13. Until now a
build split only when `MARCH_UNITS` asked for it, so nobody got the saving.

## The rule

With `MARCH_UNITS` unset, a dev `--compile` build (clang below `-O2`) is split
into

    n = min(8, weight / 2500)        one unit when n < 2

units, where `weight` is the sum over the program's TIR functions of
`8 + expr_weight body`, the measure `Llvm_units.partition` already balances the
units by (`default_units` in `bin/main.ml`). The partition rule is unchanged:
the default only chooses the count it is given.

| program | weight | units |
|---|---|---|
| `bench/compile_time_probe.march` | 323 | 1 |
| every `bench/*.march` (12 to 20 functions after `opt`) | under 1,000 | 1 |
| `test/stdlib/test_uri.march --test` | 4,455 | 1 |
| `test/stdlib/test_linear_map.march --test` | 7,464 | 2 |
| `test/stdlib/test_set.march --test` | 18,249 | 7 |
| `test/stdlib/test_dataframe.march --test` | 57,876 | 8 |
| forgepm | far above 20,000 | 8 |

- The count is a function of the program and of two constants in the
  compiler. It does not read the CPU count. The CPU count decides how many of
  the units compile at once (`units_jobs`, unchanged), so two machines build
  the same binary from the same source and the determinism oracle has nothing
  new to worry about.
- `MARCH_UNITS=1` is the opt-out. `MARCH_UNITS=<n>` and `module` work as
  before.
- One unit, whatever the switch says, for `-O2` and up (`--release`),
  `--debug-info`, `--rc-trace`, `--compile-so` and the WASM and JS targets
  (`effective_units`, conditions unchanged).
- `--hot-reload` server builds split by the same rule.
- `--emit-llvm` without `--compile` writes one file unless `MARCH_UNITS` asks
  for a split. The tools and tests that read `<file>.ll` (triage, the ir and
  determinism oracles, the codegen suites) see the IR they saw before, and
  `scripts/oracle-base.sh ir` is identical by construction, not by the corpus
  happening to sit under the floor.

## CAS key

`units_request` now tells unset, `1` and a split request apart. The codegen
tag is `units=1` for the opt-out and `units=<n>|module` for a request; unset
has no tag. Before this change unset and `1` built the same binary and shared
an entry; now they differ, so they must not.

Unset needs no tag of its own: the count comes from the TIR and from constants
in the compiler binary, and the key already covers the source and the compiler
executable's digest. If the rule ever reads the machine (CPU count, an
environment variable), the resolved count has to go into the tag.

`test/test_units.ml` pins it: a large program built unset, then with
`MARCH_UNITS=1`, is not served the first artifact; a rebuild under each setting
is a cache hit on its own binary; the two binaries differ.

## Why this rule: the measurements

4-core Linux x86-64, clang 18, `ld.lld`, z3 4.16.0. Dev build (`--opt
default`). Times are wall clock.

### A tiny program must not get slower

`scripts/compile-time-bench.sh --opt default --corpus small`
(`bench/compile_time_probe.march`, weight 323), 3 rounds, settings interleaved.
Back end is `llvm-emit` plus clang, median ms:

| edit | `MARCH_UNITS=1`/unset before | 2 | 4 | 8 |
|---|---|---|---|---|
| leaf | 124 | 125 | 129 | 147 |
| sig | 127 | 120 | 124 | 152 |
| field | 136 | 125 | 116 | 144 |

Forcing 8 units costs a 10-line program about 20 ms; 2 and 4 are inside the
noise (the whole compile is 3.1 to 3.4 s, almost all of it front end). With the
rule the program is one unit, so its build is the build it had.

### Where a split starts to pay: 18 programs between tiny and mid-size

`--compile --test` of a sample of `test/stdlib/*.march` (every sixth file by
size, the ones that build alone), warm runtime cache, each setting 3 times,
median. Back end (`cas-hash` stamp to `clang` stamp), ms:

| program | weight | 1 unit | 2 | 4 | 8 | rule gives |
|---|---|---|---|---|---|---|
| test_int_floor | 645 | 133 | 114 | 123 | 145 | 1 |
| test_merkle | 2,346 | 235 | 201 | 173 | 217 | 1 |
| test_html | 2,531 | 191 | 188 | 165 | 187 | 1 |
| test_global_pid | 4,289 | 375 | 258 | 282 | 277 | 1 |
| test_membership | 4,336 | 281 | 268 | 250 | 310 | 1 |
| test_uri | 4,455 | 256 | 237 | 216 | 230 | 1 |
| test_logger | 4,982 | 279 | 272 | 248 | 275 | 1 |
| test_bigint | 6,807 | 320 | 250 | 238 | 263 | 2 |
| test_linear_map | 7,464 | 504 | 344 | 314 | 352 | 2 |
| test_channel_socket | 8,725 | 594 | 327 | 265 | 294 | 3 |
| test_sorted_set | 13,588 | 870 | 522 | 413 | 452 | 5 |
| test_shell_render | 13,569 | 696 | 579 | 403 | 456 | 5 |
| test_set | 18,249 | 809 | 583 | 512 | 605 | 7 |
| test_net_kernel | 19,217 | 995 | 838 | 736 | 666 | 7 |
| test_fuzz_encodings | 21,633 | 1,216 | 858 | 692 | 657 | 8 |
| test_dataframe | 57,876 | 3,288 | 2,522 | 1,601 | 1,533 | 8 |
| test_cluster_node | 77,821 | 4,494 | 3,643 | 2,463 | 2,195 | 8 |

- Below a weight of about 5,000 no setting moves the back end by more than
  the run-to-run noise (about 30 ms on a 250 ms step). There is nothing to
  win, so the rule leaves those programs alone: no extra `.u<k>.ll` files, no
  change to what their build does.
- From about 7,000 two to four units cut the back end by a third to a half.
- A fixed 8 is worse than 4 for programs under about 20,000 (`test_set`: 605
  against 512 ms; `test_sorted_set`: 452 against 413), because each unit
  repeats the preamble and is scanned for cross-unit declares. A count that
  grows with the program avoids that: one unit per 2,500 reaches 8 at 20,000.

### A fixed cap against a count from the CPU count

`test_dataframe` and `test_cluster_node`, `llvm-emit` / unit compiles, ms,
median of 3. The 2-CPU rows run the same compiler under `taskset -c 0,1`
(`Domain.recommended_domain_count` follows the affinity mask, so 2 compiles
run at once).

| program | CPUs | 1 unit | 2 | 4 | 8 | 16 | 32 |
|---|---|---|---|---|---|---|---|
| test_dataframe | 4 | 676 / 2,359 | | 761 / 773 | 935 / 823 | 835 / 860 | 905 / 868 |
| test_dataframe | 2 | 971 / 2,825 | 894 / 1,267 | 780 / 1,311 | 1,004 / 1,460 | 756 / 1,444 | |
| test_cluster_node | 4 | 1,154 / 3,221 | | 1,899 / 1,057 | 1,543 / 1,008 | 1,477 / 971 | 1,533 / 1,118 |
| test_cluster_node | 2 | 1,163 / 2,969 | 1,351 / 2,110 | 1,900 / 1,923 | 1,621 / 1,735 | 1,869 / 1,918 | |

- On 4 CPUs 4, 8, 16 and 32 units compile in the same time, inside the
  noise. On 2 CPUs so do 2, 4, 8 and 16. More units than CPUs costs nothing
  measurable in clang, and fewer units than CPUs leaves CPUs idle.
- `llvm-emit` is slower split than whole on `test_cluster_node` (about 1.2 s
  with one unit, 1.4 to 1.9 s split): the cross-unit declare scan. The clang
  saving is three to five times that.
- So a count taken from the CPU count would give this machine the same build
  time as a fixed 8 and give a 2-CPU machine nothing. It would also make the
  binary depend on the machine that built it. A fixed cap of 8 keeps the
  build reproducible and uses up to 8 CPUs; a larger cap only adds `llvm-emit`
  time on today's single-threaded emitter (B2b is the package that changes
  that; the cap is one constant to raise when it lands).

### Mid-size, through the bench harness

`scripts/compile-time-bench.sh --opt default`, 3 rounds, settings interleaved,
back end median ms:

| corpus | edit | 1 unit | 2 | 4 | 8 |
|---|---|---|---|---|---|
| `test_dataframe --test` | rename_test | 3,144 | 2,462 | 1,966 | 1,692 |
| `test_dataframe --test` | add_test | 4,028 | 2,466 | 1,898 | 1,696 |
| `examples/topology_app` | leaf | 7,629 | 5,273 | 3,951 | 4,444 |

### forgepm

forgepm `3775d56`, dependencies as locked, `scripts/compile-time-bench.sh
--corpus forgepm --opt default --runs 1 --scenarios cold,edit_body`, three
rounds with the three settings interleaved in each. Medians of 3, seconds.
"default" is this change with `MARCH_UNITS` unset (8 units); "1" is the old
default. `forge test` rows end `tests-fail` (no Postgres here); the compile is
what is timed.

| scenario | driver | `MARCH_UNITS` | forge wall | llvm-emit | clang | link | back end | compiler CPU |
|---|---|---|---|---|---|---|---|---|
| edit_body | forge build | 1 | 44.1 | 6.4 | 12.5 | (in clang) | 18.8 | 43.8 |
| edit_body | forge build | 4 | 36.9 | 7.1 | 3.1 | 0.6 | 10.7 | 45.1 |
| edit_body | forge build | default | 38.6 | 8.6 | 3.2 | 0.6 | 12.4 | 47.1 |
| edit_body | forge test | 1 | 58.4 | 5.2 | 18.2 | (in clang) | 23.3 | 57.9 |
| edit_body | forge test | 4 | 42.2 | 5.8 | 5.0 | 0.2 | 11.0 | 51.5 |
| edit_body | forge test | default | 39.0 | 6.6 | 4.4 | 0.2 | 11.2 | 49.2 |
| cold | forge build | 1 | 61.1 | 6.3 | 19.6 | (in clang) | 25.8 | 75.1 |
| cold | forge build | 4 | 53.4 | 8.3 | 10.8 | 0.6 | 19.6 | 77.6 |
| cold | forge build | default | 50.3 | 7.4 | 11.1 | 0.6 | 19.2 | 72.7 |
| cold | forge test | 1 | 66.1 | 6.7 | 22.3 | (in clang) | 29.1 | 79.2 |
| cold | forge test | 4 | 56.5 | 6.1 | 12.3 | 0.2 | 18.6 | 83.5 |
| cold | forge test | default | 55.3 | 6.2 | 12.0 | 0.2 | 18.3 | 81.2 |

- The clang step after a body edit is a quarter of what it was (12.5 to 3.2 s
  under `forge build`, 18.2 to 4.4 s under `forge test`). The whole `forge
  build` is 5.5 s shorter and the whole `forge test` 19 s shorter.
- The default and a fixed 4 are inside the noise of each other, as #1662
  found for 4 against 8. The machine drifts: the one-unit body-edit `forge
  build` was 59.7, 44.1 and 43.3 s in the three rounds, the default 42.4, 36.1
  and 38.6 s.
- `llvm-emit` is 1 to 2 s longer with 8 units than with one in some rounds
  (one thread writes every unit). It is the part B2b makes parallel.

## Tests

`test/test_units.ml`, group `units`, three new cases (all `Slow`: each builds
real binaries):

- a small program built with the switch unset is one unit;
- a generated 280-function program is split with the switch unset, runs, and
  `MARCH_UNITS=1` builds one unit with the same output from a separate cache
  entry (each setting's rebuild is a hit on its own binary, and the two
  binaries differ); `--emit-llvm` alone writes one file;
- on the same program `--opt 2`, `--rc-trace` and `--debug-info` build one
  unit with the switch unset; a `--hot-reload` build is split, publishes the
  slots the one-unit server publishes and prints the same output; a second
  directory with its own cache emits the same number of units with the same
  text.

`scripts/units-oracle.sh` builds its reference with `MARCH_UNITS=1` (it used
"unset", which is no longer one unit) and accepts the setting `auto` for the
default.

## Validation (2026-12-24, 4-core Linux x86-64, clang 18, z3 4.16.0)

- `scripts/oracle-base.sh ir` against the merge-base `cb9d617d`: identical
  across 656 programs. Proven red first with a compiler perturbed on purpose
  (the default made to apply to `--emit-llvm` too, with a floor of 100): 544
  of the 656 manifests changed.
- `scripts/determinism-oracle.sh --corpus small`: deterministic across 35
  programs and 4 conditions, with the switch unset and again with
  `MARCH_UNITS=8` (the oracle builds with `--emit-llvm`, which the default
  does not split, so the second run is the one that emits units).
- `scripts/units-oracle.sh --units "auto 8"` over the 629 programs of
  `bench/` and `test/native/`, reference `MARCH_UNITS=1`: 1,087 builds with
  the same stdout and exit status, 37 compared on status only, 34 linked but
  not compared (run over the time limit), 50 programs the one-unit build
  cannot build alone, 0 different.
- Two-node: the 19 scenarios whose `scenario.sh` builds a `--hot-reload`
  server or a `--compile-so` patch pass with the switch unset, and all 19
  pass again with `MARCH_UNITS=8` on every node. The second run matters:
  these nodes are small (`hot_new_slot`'s node is one unit under the
  default), so only a forced count makes them split servers. A hot-reload
  server that the default does split is covered by `test/test_units.ml` and
  by forgepm's `forge build` above.
- Suites run here: `eval`, `codegen`, `stdlib`, `stdlib_march`, `test_jit`
  and the `units` group of `compiler` pass. One `stdlib` case
  (`MARCH_SANITIZE binary exits 0`) failed first because the container had no
  sanitizer headers and passed once `libclang-rt-18-dev` was installed. The
  whole `compiler` suite did not finish inside the script's 40-minute limit on
  this machine (no failure before the cut); `refinecheck`, `errors`,
  `test_reports`, `captures`, the rest of `compiler` and the LSP suites
  (`linol` and `lwt` are not in the container's switch) were left to CI, where
  every Linux job passed on the PR.

## Re-validation after merging `main` at `6a6d4446`

`main` gained per-function IR numbering (#1668), the hash-walk change (#1666)
and parallel unit emission (#1669) while this was open. With #1669 a split
build emits its units in forked child processes, so together with this change
that is the path of every large dev build. The runs above predate that merge;
these were repeated on the merged tree (same machine):

- Release IR: `MARCH_ORACLE_FLAGS="--opt 2" scripts/ir-oracle.sh`, baseline
  from an export of `main` at `6a6d4446`, check on this tree: identical across
  656 programs. Proven red with a compiler perturbed on purpose (no `-O2`
  guard, the default applied to `--emit-llvm`, floor 100): 543 of 656
  manifests changed. `scripts/oracle-base.sh` could not record this baseline
  itself: `main` at that commit has two `(modules ...)` fields in one library
  of `test/dune` (#1666 and #1668 each added a module on the same line), so
  dune rejects the tree. The export was built with this branch's `test/dune`,
  which joins the two lists; nothing else in it differs from `main`.
- `scripts/determinism-oracle.sh --corpus small`: deterministic, 35 programs
  and 4 conditions, unset and with `MARCH_UNITS=8`.
- `scripts/units-oracle.sh --units "auto 8"`: 629 programs, 1,087 builds the
  same, 37 status-only, 34 link-only, 50 not buildable, 0 different.
- Two-node: the same 19 scenarios pass with `MARCH_UNITS=8` on every node.
- `units` group of `compiler`: 21 cases pass, with #1669's two parallel-emit
  cases.
- forgepm, medians of 2, seconds, `MARCH_UNITS=1` against unset:

  | scenario | driver | 1 unit | default | clang step, 1 unit | clang step, default |
  |---|---|---|---|---|---|
  | cold | `forge build` | 66.4 | 62.7 | 22.1 | 12.6 |
  | cold | `forge test` | 66.6 | 64.2 | 24.4 | 13.4 |
  | body edit | `forge build` | 48.1 | 43.8 | 13.2 | 3.5 |
  | body edit | `forge test` | 54.0 | 40.5 | 18.3 | 4.6 |

## Not covered

- A cross build (`--target`, `zig cc`) of a program large enough to split: the
  unit compiles use the same driver and flags as the one-unit command, but no
  machine here has `zig`.
- macOS (`ld64`): covered only by CI's macOS shard.
- Follow-ups are filed in
  `specs/todos/2026-12-24-march-units-default-followups.md`.
