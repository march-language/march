# CI time cuts: plan (2026-12-04)

Five changes that cut CI job-minutes without dropping a check that can catch something no other
job catches. A-D come from an audit of main CI run 47329277072 (~563 Linux and ~98 macOS
job-minutes); E from measuring `scripts/refine-verdicts.sh` locally. Each item lands as its own
PR, with the measured CI time before and after in its `specs/progress/` entry. Suite times vary
20-40% between runs, so compare against several main runs, not one.

Background: the macOS `test (macos-26, all)` job is CPU-bound on a 3-core runner (running its
suites in more processes was tried in PR #1415 and gave nothing,
`specs/progress/2026-12-04-ci-refinecheck-heavy-groups-first.md`), so it only gets shorter by
doing less. Work removed before its last two suites start (~minute 43) shortens it by about a
third of the slot-time removed.

| Item | What | Est. saving | Coverage lost |
|---|---|---|---|
| A | macOS `test`: OS-independent suites and groups run on Linux only | 8-11 macOS min, every run | ~none |
| B | macOS: 3 of the 6 slow `upgrade-from` cases | 3-5 macOS min, every run | low |
| C | `macos-checks`: only the property groups that call the compiler | 3-4 macOS min, every run | a second random seed on macOS |
| D | main only: `lazy-lower-gate` folded into `determinism` | ~10 Linux min per main run | none |
| E | `refine-agreement`: non-x86 legs check only the fixtures that ask a distinct query | ~7 macOS min per main push (and aarch64) | none (by construction, checked each run) |

Suggested order: see "Goal and order" below (it replaces an earlier A/E-first order).

## Goal and order: PR throughput on a fixed runner pool, coverage kept

The account has 20 Linux and 5 macOS runners for all runs together. A PR run's longest job
is ~66 min, but PR runs take 147-187 min end to end: the rest is jobs waiting for a runner,
because ~8 runs overlap. So what limits throughput is total job-minutes, not the longest job
and not the dependencies between jobs. Per PR run: ~460 Linux min (23 min of the 20-runner
pool) and ~78 macOS min (16 min of the 5-runner pool). Linux is the tighter pool.

Measured over the last 300 `ci.yml` runs (24 Nov - 4 Dec 2026; a job cancelled while queued
counted as zero):

| Where the minutes go | Linux | macOS |
|---|---|---|
| PR runs cancelled by a newer push (58 runs; median 369 Linux min each, median life 60 min) | ~15% | ~13% |
| PR runs that failed (33 runs, full cost each) | ~12% | ~13% |
| of all runs: minutes spent after the run's first job had failed | 4% | 3% |
| main runs that failed (22 of 65) | ~9% | ~10% |

Levers, by size, with what each costs in coverage:

1. **Superseded runs (~15%).** A push that replaces a run 27-102 min old throws its minutes
   away. Options: a cheap first tier (build, doc-lint, a quick suite; ~10 min) that the heavy
   jobs `needs`, so a run replaced early costs little and a PR that does not build costs
   almost nothing; and fewer pushes per PR (mean 2.0, max 8). No coverage cost. The tier adds
   ~10 min to a lone run's wall time.
2. **Fixed refinement cost per compile** (`specs/todos/2026-12-04-refine-check-fixed-cost-per-compile.md`):
   ~26% of every fixture compile, in every job that compiles fixtures. No coverage cost;
   compiler work, guarded by the refine and ir oracles.
3. **A, B, C, E below:** ~17 of ~92 macOS min per run, E on main pushes only.
4. **Stop a run at its first failed job (4%).** Costs information: later failures in the same
   run are not seen until the next push. Not recommended without evidence it saves pushes.
5. **D below:** ~10 Linux min per main run.
6. **Fewer shards (~2%).** Setup plus build is ~2 min per job; merging the small jobs
   (`captures` 8 min, one shard each off sanitize-gate, two-node, property-tests) saves 8-10
   min per run and makes a lone run slower. Do it last: the right count depends on 1-5.
7. **Choosing jobs from the changed paths (~1%).** With rules strict enough to keep coverage
   (a job is skipped only when every changed file is on a list it cannot read), 7 of the last
   80 merged PRs could skip the refinecheck shard and 4 the compiled-path jobs: most PRs touch
   `bin/main.ml` (26), `lib/tir` (22), `lib/typecheck` (17) or `test/dune` (16), and every test
   binary links nearly every library. `scripts/affected.sh`'s rules skip far more (41 of 80
   for refinecheck) but are dev-loop rules, too loose for a merge gate.

Not measured: how many of the failed runs were flakes. A flaky failure costs a whole rerun,
so the known flakes (`.claude/skills/steward`) may be worth more than items 4-7.

## A. macOS: OS-independent work runs on Linux only

The rule is the one `test/dune` ("CI sharding") and `test/run_codegen.ml` already apply: a
suite whose answer cannot depend on the OS or arm64 runs on Linux only under
`MARCH_CI_SKIP_OS_INDEPENDENT=1`. Linux keeps running all of it.

| Target | Mechanism | Keep on macOS | macOS s |
|---|---|---|---|
| `run_dep_grants` (`test/dune:105`) | add `(<> %{env:MARCH_CI_SKIP_OS_INDEPENDENT=} 1)` to its `enabled_if`, as `run_captures` has | the one "symlink out of a granted root" case, if it is worth a group of its own | 245-428 |
| `test_hcr_manifest_diff` (`forge/test/dune:255`) | `enabled_if` on the stanza and its rule (it only diffs two `.hcr_manifest`s; the dylib link stays covered by `upgrade-from` and run_compiler's `hcr_closure_codegen`) | - | 173-247 |
| `test_emit_core_ast` (`test/dune:1622`), `test_entry_rule` (`forge/test/dune:58`) | `enabled_if` | - | ~100 |
| the 63 `--target js` rules in `test/dune` (march to JS, then node; no clang, no native runtime) | `enabled_if` on each rule, generated mechanically; or move them into a `js/` subdir with one `(subdir ...)`-level gate | - | ~60-180 |
| `run_eval` (`test/run_eval.ml`) | `Test_helpers.keep_os_sensitive` with a keep-list | the signal-watch group (`test/test_eval.ml:5211`) and the `march repl`/`march test` subprocess cases | ~200 of 254 |
| `test_stdlib_march` (`test/dune:1585`) | a keep-list over its files | the socket/websocket/channel_socket files (`test/test_stdlib_march.ml:472-592`) | ~120 of 151 |
| `test_z3_lookup` (`test/dune:1495`) | keep-list | `lookup`, `probe` (exe-relative and symlink path resolution); drop `driver`, `rlimit` (cold `--check` runs: refinement logic, like the Linux-only refinecheck) | ~140 of 157 |
| `test_build_check` (`forge/test/dune:104`) | a keep-list; forge tests do not link `march_test_helpers`, so add a 10-line equivalent to forge's test helpers (same rule: an unknown group name is an error) | "forge build", "forge run" (FFI), the 3 symlink cases | ~250 of 357-550 |

Steps:
1. One PR per mechanism family (whole-stanza gates; keep-lists), so a reviewer can check each
   list against its source.
2. Every keep-list fails on an unknown group name (`keep_os_sensitive` already does), so a
   renamed group fails at once instead of silently leaving macOS.
3. Update `.github/workflows/README.md` (the macOS row) and the "CI sharding" comment in
   `test/dune`.
4. Verify: `MARCH_CI_SKIP_OS_INDEPENDENT=1 dune runtest` locally lists exactly the expected
   suites; unset, nothing changes (`dune runtest` runs the same test count as before). On CI,
   compare the macOS Test step with the last 5 main runs.

Risk: a group judged OS-independent that is not. Mitigation: the keep-lists name what stays
and why, as `run_codegen.ml` does; anything in doubt stays.

## B. macOS: 3 of the 6 slow `upgrade-from` cases

`forge/test/test_upgrade_from.ml:250` has 7 cases, run 3 at a time by
`forge/test/run_cases_parallel.sh`. Keep the three that each use a distinct OS path:
`a clean upgrade` (reload socket + loading the patch into the process), `a patch that spawns a
task...` (the patch running against the host process's runtime: Mach-O vs ELF symbol
resolution), `the same patch through the in-cluster control plane` (TCP, two processes). Run on
Linux only: `entry module's own top-level functions` (naming in the compiler), `drops messages`
(portable counters; also a filed flake,
`specs/todos/2026-11-27-flake-upgrade-from-drops-feeder-finishes-first.md`), `migrate_msg`
(compiler logic; run_stdlib's "HCR migrate_msg" case still runs on macOS).

Mechanism: `run_cases_parallel.sh` takes an optional `MARCH_CASES_SKIP` (case descriptions, one
per line), set from the stanza under `MARCH_CI_SKIP_OS_INDEPENDENT=1`. A skip entry that
matches no case is an error. The script prints the skipped cases, so the log shows them.
Saves ~850 process-seconds on macOS.

## C. `macos-checks`: only the property groups that call the compiler

`ci.yml` (`macos-checks`, "Property tests") builds a filter of every group but the oracle and
runs 39 cases in ~5.5 min. Only `record-update converged` and `cli: timings` shell out to the
compiler; the rest (`type soundness`, `tir *`, ...) are pure QCheck over OCaml code, already
run by the Linux `property-tests` shards. Change the filter to those two groups, by name, and
fail if either is missing from `test_properties.exe list`. Keep the `@vault-scale` step (OS-
sensitive on purpose). Saves ~3-4 macOS min; loses a second random sample of the pure groups
on another OS.

## D. main only: fold `lazy-lower-gate` into `determinism`

On pushes to main, `determinism` (2 shards, `--corpus all`) already compiles every IR-corpus
program 4 times with the default flags, which is `lazy-lower-gate`'s "lazy" side
(`scripts/lazy-lower-gate.sh:98`). Add one `--disable-pass lazy-lower` compile per program to
`scripts/determinism-oracle.sh` (a `--lazy-identity` flag) and compare its `.ll` with condition
1's, byte for byte, with the same SKIP rule as the gate. Then run the `lazy-lower-gate` job only
on pull requests (`if: github.event_name == 'pull_request'`); PRs run determinism's small
corpus, so they keep the gate.

Must move with it, or coverage is lost: the gate's extra inputs (`test/cap_conformance`, the
multi-file `test/native/*/entry.march`, `demo/`), its "engaged on at least 100 programs" check
and its `--self-test` (eager side with `--disable-pass opt` must go RED). Saves ~10 Linux min
per main run (~+2.5 min per determinism shard, minus the 15.7 min gate). Smaller than A, since
main runs are coalesced.

## E. `refine-agreement`: check only the fixtures that add a query

**What the job does.** Each leg (darwin-arm64, linux-x86_64, linux-aarch64) runs
`march --check --refine-report-sites=all` over 962 fixtures (`test/native`,
`specs/lang/types/{accept,reject}`) and the compare job diffs the verdict lines. The darwin leg
is 22.6 macOS min (verdicts step 17.8) on every main push.

**Measured locally** (4 cores, z3 4.16.0):
- Full run: 8m28s-8m45s, 379,127 verdict lines, 1,693 distinct queries (VC cache entries).
- 99.95% of verdict lines are stdlib sites: 939 of 962 fixtures print the same 394 stdlib lines;
  128 fixtures print any user line at all. So "report the stdlib's sites once" saves only the
  report overhead (~13%: `--refine-report-sites=all` vs plain `--check`, 65 s vs 57 s over 33
  fixtures). Each fixture's cost is the compile itself.
- Selecting fixtures by their verdict lines (user lines, or a stdlib set that differs from the
  common one: 144 fixtures) is NOT enough: that selection asks 1,316 of the 1,693 queries. 377
  queries come from fixtures that print nothing of their own.
- Selecting by queries works. The script lists the shared VC cache before and after each
  fixture; a fixture that saw a new entry appear is selected (in parallel runs a fixture can be
  charged for another's entry: the selection can only grow, never miss a query). 545 fixtures,
  plus the 144 above, = 582. Run alone with a fresh cache, those 582 ask **all 1,693**
  queries, in 5m20s (37% less than the full run).

**Change.**
1. `scripts/refine-verdicts.sh`: `--attribute` (write `OUT/selection.txt`: fixtures that added a
   cache entry, plus those with a user line or a non-common stdlib set, plus one representative)
   and `--fixtures FILE` (run only those). Also print the distinct-query count (cache entries).
2. `ci.yml`: the linux-x86_64 leg runs the full corpus with `--attribute` and uploads the
   selection; the darwin-arm64 and linux-aarch64 legs `needs` it and run `--fixtures`. The legs
   become sequential: refine-agreement's wall time grows by ~10 min, off the critical path (it
   runs on main pushes and refine PRs).
3. Compare job: diff each non-x86 leg against x86's lines for the same fixtures, and require each
   leg's distinct-query count to equal x86's. That count check enforces "every distinct query is
   still proved on every platform" (the script's own promise) on every run, not just today.
4. Red proof: drop a third of the selection; the count check must fail.

**Saves** ~40% of the darwin and aarch64 verdict steps: ~7 macOS min per main push.

**Not covered by the new scheme**, stated for the reviewer: an unselected fixture's lines are not
printed on darwin. They are made only from queries the selected fixtures also ask (answered by the
same darwin z3) and from the front end, which is deterministic across platforms (the
determinism oracle checks it per platform). A front end that differs by platform without changing
any query would go unseen; today it would show up as a differing verdict line.

**Optional, not recommended:** a user-sites-only report mode that lets the stdlib-body skip
(`refine_skip_stdlib_bodies`) stay on would save the other ~13%, but that skip is proven
invisible only for diagnostics, not for per-site verdicts; it would need the refine oracle and
more proof for a small gain.
