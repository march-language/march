# CI and automation

What each workflow in this directory runs, when, and what a red one means.
The workflow files carry the detailed history (why a timeout is what it is,
which incident a check exists for); this page is the map.

**Runner budget.** The `march-language` org is on GitHub's free plan: at most
**20 concurrent Linux jobs and 5 concurrent macOS jobs across the whole org**.
One `CI` run asks for 24 jobs (22 Linux, 2 macOS); on 2026-10-07, before
that day's trims, it measured about 370 Linux and 88 macOS job-minutes, so
runs from different PRs queue behind each other. What
costs queue time is job-minutes on each pool, not job count: splitting a job
only pays if the pieces add up to about the same minutes. On macOS they did not
(one 32 min `dune runtest` became 67 min across four shards), so macOS runs the
suite unsharded. Be most careful with macOS: 5 slots for the whole org.

Measured again over 2026-12-14..15 (88 runs): a green PR run cost about 530
Linux and 90 macOS job-minutes and its slowest job took 60-70 minutes, yet runs
took 3-4 hours, because jobs waited 1-3 hours for a slot. Only 46% of the
Linux minutes went to runs that ended green; 29% went to runs that ended red
and 24% to runs a newer push cancelled. So the cheapest minutes to save are the
ones a run spends after its verdict is settled (see "first failure" below),
and a job that leaves cores idle (see `MARCH_TEST_PROCS` in the `test` rows).

## Workflows at a glance

| Workflow | Trigger | Purpose |
|---|---|---|
| [`ci.yml`](ci.yml) | every PR and push to `main`, **except Markdown-only changes** | The merge gate: tests, corpora, sanitizers, property/oracle checks. |
| [`doc-lint.yml`](doc-lint.yml) | every PR and push to `main` | Seconds-long doc and source-level checks, including on Markdown-only changes. |
| [`nightly.yml`](nightly.yml) | 00:00 UTC; manual | Publishes a `nightly-YYYYMMDD` prerelease when `main` is green and has moved. |
| [`perf-ab.yml`](perf-ab.yml) | 03:00 UTC; manual | Same-box performance A/B of the last release tag against `main` (`scripts/perf-ab.sh`); uploads the table. A report: red only on an invalid comparison, a failed self-test, or a regression when dispatched with `fail_on_regression`. |
| [`release.yml`](release.yml) | push of a `v*` tag; manual | Builds and publishes a versioned release, only if the tag's commit is green on `main` (`gate`). Run manually with a `tag` to rebuild an existing release's archives and replace them. |
| [`build.yml`](build.yml) | called by nightly/release | Builds the three distributable archives. Not triggered on its own. |
| [`gen-stdlib-docs.yml`](gen-stdlib-docs.yml) | push to `main` touching `stdlib/**` | Regenerates the committed stdlib API pages (`docs/docs/stdlib/`), checks them, and opens a PR from `bot/stdlib-docs` if they changed. |
| [`gen-browser-repl.yml`](gen-browser-repl.yml) | push to `main` touching `lib/**`, `stdlib/**`, `js/**`, the JS runtimes or the Tetris demo | Rebuilds the committed in-browser REPL, live compiler and Tetris playground files (`scripts/build-browser-repl.sh`), smoke-tests them, and opens a PR from `bot/browser-repl` if they changed. |
| [`sync-docs-search-index.yml`](sync-docs-search-index.yml) | push to `main` touching `docs/**` | Regenerates the Pagefind index (`docs/pagefind/`) when it is stale and opens a PR from `bot/search-index`. |
| [`deploy-pages.yml`](deploy-pages.yml) | push to `main` touching `docs/**` | Publishes the separately built site to `march-language.github.io`. |
| [`march-lean-dispatch.yml`](march-lean-dispatch.yml) | push to `main` touching the type corpus/checker | Tells the independent Lean re-checker (`march-lean`) to re-run. |
| [`cleanup-decision-graphs.yml`](cleanup-decision-graphs.yml) | PR closed | Deletes that PR's decision-graph PNGs. |

Shared setup lives in two composite actions:
[`../actions/march-setup`](../actions/march-setup/action.yml) (OCaml + cached
opam deps, the C libraries the runtime links, z3, optionally zig and the
linux/amd64 cross sysroot) and [`../actions/opam-deps`](../actions/opam-deps/action.yml)
(caches `~/.opam`, saving ~2.3 min per job).
[`../actions/apt-mirror-fallback`](../actions/apt-mirror-fallback/action.yml) runs
before any `apt-get install` on Linux (`opam-deps` calls it first, and so do the
jobs that install system packages without the shared setup): when the runner's
default apt mirror does not resolve, or resolves but trickles (a 1.5 MB index
that takes over 15 s, or the job's own packages not downloaded within 3
minutes; it fetches those ahead of the install), it points apt at mirrors outside ubuntu.com
for the rest of the job. It also switches off the image's vendor apt sources
(a 403 from `packages.microsoft.com` used to fail `apt-get update`) and makes
apt retry failed downloads. A new job that calls `apt-get` without `march-setup` or
`opam-deps` needs that step too.

## `ci.yml`: the merge gate

A change whose files are all `*.md` skips `ci.yml` entirely (`paths-ignore`);
nothing in it reads the repo's Markdown. So does one that touches only the
site's chrome under `docs/` (`_layouts/`, `_config.yml`, `Gemfile*`, `CNAME`,
`pagefind/`, `.png`/`.webp` images), the bot-owned in-browser March under
`docs/assets/` or the bot-owned stdlib pages (`docs/docs/stdlib/`), alone or with Markdown. The rest of `docs/`
is read by `browser-repl` or `conformance` and is not ignored. Mix in any other
file and it all runs. `doc-lint.yml` still runs on those changes, since its
checks are the ones that read Markdown. `main`'s branch rule requires
`ci.yml`'s checks, which never report on such a change, so `doc-lint.yml`'s second job
(`docs-only-checks`, `scripts/docs-only-checks.py`) posts them as passed after doc-lint
succeeds, when every changed file is in that `paths-ignore` list. One other file and it
posts nothing. It cannot do so on a pull request from a fork.

**Draft pull requests run none of `ci.yml`.** Every job without a `needs` is
guarded on `draft`, so a draft's run finishes in seconds with every job
skipped; `doc-lint.yml` still runs. Marking the PR ready for review starts the
full run. Open a PR as a draft while you are still pushing to it.

**On a pull request the first failure cancels the rest of the run.** Every
job ends with a step that runs `gh run cancel` when the job failed, so the
jobs still queued or running stop holding slots for a run that is already
red. You see the first failure only; the run's other jobs show as cancelled,
not passed. **So does the job that failed**: it is still running when its own
cancellation lands, and GitHub has no way to cancel the others alone. What
names it is a commit status, `ci first failure: <job>`, which the step posts
before cancelling (`.github/actions/first-failure`); a re-run that passes turns
it green. To let every job finish (to collect all failures in one go, or
when a known flaky job would otherwise take the run down), label the PR
`ci-run-all` before pushing. "Re-run failed jobs" on such a run re-runs the
cancelled jobs as well as the failed one. Pushes to `main` and manual runs are
never cut short. A new job must end with the same step (copy it from any job that checks the
repo out; the two `refine-agreement` helper jobs do not, and have none).

A newer push to a PR cancels that PR's older run (`concurrency`,
`cancel-in-progress`). Pushes to `main` share one concurrency group without
cancel-in-progress: the run already in flight finishes and gets its verdict,
but only the newest merge stays queued behind it (GitHub cancels the older
pending run in a group). So a burst of merges costs one run, not one per
merge, and intermediate `main` commits get no verdict of their own; the
nightly gate skips cancelled runs and reads the next completed one.

`ci.yml` and `doc-lint.yml` can also be run by hand
(`gh workflow run ci.yml --ref REF`), which is how a commit that got no verdict
gets one before a release. A manual run does everything a push to `main` does
(the full determinism corpus included), ignores `paths-ignore`, and has a
concurrency group of its own, so a merge cannot cancel it.

Every check is its own job so the critical path is the slowest job, not the
sum. There is no required-check list in branch protection; "green" means every
job below, plus `doc-lint`, passed.

```
test (ubuntu) × codegen | refinecheck | compiler | rest | forge
test (macos, all)
macos-checks (macos)
two-node (ubuntu) × 1/3 | 2/3 | 3/3
sanitize-gate (ubuntu) × 1/3 | 2/3 | 3/3
bench-gate (ubuntu)
conformance (ubuntu)
tree-sitter (ubuntu)
browser-repl (ubuntu)
h2spec-gate (ubuntu) ─┬─ h2spec (ubuntu)
                      ├─ quic-tls (ubuntu 26.04)
                      └─ quic-march (ubuntu)
refine-agreement-gate (ubuntu) ─┬─ refine-agreement × darwin-arm64 | linux-x86_64 | linux-aarch64 ── refine-agreement-compare
                                └─ refine-skip-gate × 1/3 | 2/3 | 3/3 (also needs ocaml-build)
ocaml-build (ubuntu) ─┬─ property-tests × soundness | tir | rest ─┐
                      │                                           └─ property-coverage
                      ├─ cross-linux-oracle
                      ├─ determinism
                      ├─ lazy-lower-gate
                      └─ property-oracle × 2
```

| Job | What it checks | If it's red |
|---|---|---|
| `doc-lint` (in `doc-lint.yml`) | `scripts/check-docs.sh` (dead source pointers, stale stdlib counts, corpus INDEX counts, quarantine inventory, `docs/` language chapters match `scripts/gen-lang-docs.py` output); `scripts/test-run-tests.sh` (the test runner's own failure reporting); PRs must not touch the bot-owned `docs/pagefind/`; `runtime/sources.list` agrees with every C link list; no plain store to an actor's refcount word. | Almost always a doc/manifest edit you forgot. The error names the file. |
| `test (macos-26, all)` | `dune runtest` with `MARCH_CI_SKIP_OS_INDEPENDENT=1`: the four ubuntu shards' work in one job on macOS, minus the suites whose answer does not depend on the OS (refinecheck, golden diagnostics `run_errors`, the `lsp/test` suites) which run on Linux only. In the suites that mix both kinds it runs only the OS- or arm64-sensitive groups or cases named in a keep-list (`Test_helpers.keep_os_sensitive`): `test/run_codegen.ml`, `test/run_compiler.ml`, `test/run_stdlib.ml`, `test/run_eval.ml`, `test/run_dep_grants.ml`, `test/test_stdlib_march.ml`, `test/test_z3_lookup.ml` and `forge/test/test_build_check.ml`. A new group or case there runs on Linux only until it is added; a name that matches nothing is an error. `MARCH_TEST_PROCS=2` runs the groups of `run_compiler`, `run_codegen` and `run_stdlib` in two processes and prints each group's time; `run_stdlib`'s server and socket groups run alone. Also Linux-only since 2026-12-04, whole: the `--target js` rules in `test/dune` (march to JS, then node), `test_emit_core_ast`, and in `forge/test`, `test_entry_rule` and `test_hcr_manifest_diff` (each gated by the same env var in its dune stanza). Of the 7 `upgrade-from` cases it runs 4 (`a clean upgrade`, the task-spawn case, the in-cluster control-plane case and the quick refusal): `forge/test/dune` sets `MARCH_CASES_SKIP`, which `forge/test/run_cases_parallel.sh` reads (an entry that matches no case is an error; each skipped case is printed), for the entry-module, drops-messages and `migrate_msg` cases. Everything else, including every `test/native` compile-and-run fixture, runs unfiltered. | Whatever suite failed; reproduce as for the matching ubuntu shard. |
| `test (ubuntu, codegen)` | `dune build @test/runtest-run_codegen`: the LLVM codegen suite (`test/test_codegen.ml` and friends), including native compile-and-run cases. Its alcotest groups run in one child process per core (`MARCH_TEST_PROCS=$(nproc)`, `Test_helpers.run_groups`), printed as for `refinecheck` below. | A codegen or runtime regression; reproduce with `scripts/run-tests.sh codegen`. A group that fails only in CI may depend on another group's files or ports: `MARCH_TEST_PROCS=4 dune build --root . @test/runtest-run_codegen --force` runs it the way CI does. |
| `test (ubuntu, refinecheck)` | `@test/runtest-test_refinecheck`: the z3-backed refinement checker corpus, its alcotest groups spread over one child process per core (`MARCH_TEST_PROCS=$(nproc)`, `Test_helpers.run_groups`). Each group's output prints whole under a `==> [k/N] group (secs)` header; the last lines list the slowest groups and every failed one. | `scripts/run-tests.sh refinecheck` (needs z3 on PATH; also runs the groups in parallel). One group alone: `MARCH_TEST_GROUP=<group> ./_build/default/test/test_refinecheck.exe -e`. |
| `test (ubuntu, compiler)` | `@test/runtest-run_compiler`: frontend, typecheck, capabilities, CAS, CLI behaviour. Groups in one child process per core, as `codegen`. | `scripts/run-tests.sh compiler`; the CI shape is `MARCH_TEST_PROCS=4 dune build --root . @test/runtest-run_compiler --force`. |
| `test (ubuntu, rest)` | `MARCH_CI_RUNTEST_SPLIT=1 dune build @test/runtest @lsp/runtest`: everything else under `test/` and `lsp/` (eval, stdlib, JIT, LSP, the native golden rules, snapshots, C unit tests, and `run_authority`, the run-time authority suites, moved out of `run_compiler` in November 2026 when they took the `compiler` shard past 75 min; `MARCH_TEST_PROCS=2` runs its groups, and `run_stdlib`'s, in two processes). The env var drops exactly the suites the other shards run (the three above, `run_cap_conformance`, `run_errors`, `test_jit`, `run_dep_grants` and `run_captures`); see the comment over the test runners in `test/dune`. Fails first if a dune file outside `test/`, `lsp/` and `forge/` declares tests, since no ubuntu shard would run them. | `dune build --root . @test/runtest @lsp/runtest` locally (without the env var, which runs the other three as well). A "tests declared outside" error: add that directory to this shard's alias list in `ci.yml` and to the check. |
| `test (ubuntu, forge)` | `dune build @forge/runtest`: every `forge/test` suite, including the hot-reload ones (`upgrade-from`, `deploy-e2e`, `hcr-manifest-diff`, `release_build`, `build_check`). Split from `rest` in November 2026, when the two together were the workflow's long pole. Also `@test/runtest-run_errors`, the golden rendered-diagnostic corpus (~32 CPU-minutes), moved out of `rest` on 2026-11-15: `rest` ran 50-58 min against its 75 min step timeout and timed out on every slow runner. Also `@selfhost/runtest`: the compiler frontend pieces written in March (`selfhost/`) against the OCaml modules they port, about three minutes. | `dune build --root . @forge/runtest`, or one suite through its alias in `forge/test/dune`. |
| `test (ubuntu, captures)` | `dune build @test/runtest-run_captures @test/runtest-run_dep_grants @test/runtest-run_cap_conformance @test/runtest-test_jit`: the REPL JIT suite (`test_jit`, ~10 CPU-minutes; moved from `forge` on 2026-12-30 to give that step room), capability conformance in five runtimes (`run_cap_conformance`; moved from `forge` in PR #1710, where it was the last suite to finish when that step hit 75 min), dependency grants (`run_dep_grants`, ocap phase 6: the grants file, package membership and grants enforced in every runtime; moved from `forge` in PR #1698, where it took 36 min beside the other suites), and capture sets (ocap phase 8a): the set algebra, capture inference, the golden `--dump-captures` corpus and the soundness oracle over the capability conformance corpus. About 15 CPU-minutes of cold `march --check` and interpreter runs. Its own shard since PR #1323: inside `forge` it took that step past 75 min and starved `upgrade-from`. Not run on macOS (nothing in it depends on the OS). | `scripts/run-tests.sh captures` |
| Failure evidence (`test`, `two-node`, `sanitize-gate`) | Not a check: what a failed job keeps. Each of these jobs runs `scripts/ci-evidence.sh setup` before its tests, tees the test step into the evidence directory, and on failure runs `scripts/ci-evidence.sh collect` and uploads the directory as `evidence-<job>-<shard>` (7 days). It holds: the step's full log (`test.log`, `two-node.log`, `sanitize.log`); on Linux, core files (`kernel.core_pattern` points there; a stock runner pipes cores to apport, which drops them for unpackaged binaries), `cores/backtraces.txt` with `$_siginfo` and every thread's backtrace for the first 8, and the executable each core came from under `binaries/`; on macOS, the crash reports written to `~/Library/Logs/DiagnosticReports` during the job (no macOS core files); `dune.log` (`_build/log`); the work directory of every failed two-node scenario (each node's binary, stdout, stderr, golden diff); and from `sanitize.sh` each failure's ASan binary, output and compile log (ASan builds do not dump core). `scripts/test-ci-evidence.sh` (run by `doc-lint.yml`) checks `collect` against a staged failure. | A bare `Segmentation fault (core dumped)` from a `sh -c ./native_X` rule: open the `Collect failure evidence` step, or download the artifact (`gh run download <run-id> -n evidence-test-ubuntu-24.04-rest`) and run `gdb binaries/<exe>.<pid> cores/core.<pid>.*`. `si_code` 128 (`SI_KERNEL`) means the kernel forced the signal (a frame it could not push), a small positive code a real fault the runtime handler never got to, 0 or a negative one a signal sent by a process (`kill`, `tgkill`). File the artifact's contents with the todo: the artifact expires. |
| `two-node (K/3)` | Every `test/two_node/<scenario>`, split over three shards by `scripts/two-node.sh --list K/3` (round-robin over the sorted list): two real OS processes, a fault injected from outside, per-node goldens. Shard 1 also runs the `node_discovery` soak (200 runs diffed against the golden, a torn-stdout guard). | `scripts/two-node.sh <scenario>`; `scripts/two-node.sh --list K/3` shows which shard owns it. A shard timing out with every scenario `ok` means the list outgrew the shards: add one (see the job's comment), don't raise the timeout. Two scenarios are known flaky on `main`; check `main`'s own runs before blaming your diff. A scenario that needs a helper exe (`test/hcr_deploy.exe` for the hot-deploy ones) declares it with `need_built`, and the job also builds it up front. Before the scenarios, a precompile step compiles the shard's nodes 4 at a time (`scripts/two-node.sh --precompile`); a scenario reuses a prebuilt binary only for an unflagged node with identical source and toolchain stamp, so a precompile problem can only cost time. |
| `bench-gate` | Compiles every gated `bench/*.march` at `--opt 2`, runs it, checks the printed value. The only place benchmarks run in CI. | A benchmark stopped compiling or computes a different answer (not a timing check). |
| `conformance` | Ubuntu only. `@types-check` (static-semantics corpus) and `@grammar-check`, the refinement obligation ratchet, the refinement must-reject corpus (`specs/lang/refine/check_refine.sh`: every fixture must be reported violated), `@vault-scale`, doc notebooks (`.scrollmd`) compile, stdlib `march>` doctests, and `@demo/demo` (compiles every `demo/*.march` program; nothing else in CI builds `demo/`). (The coverage-audit ratchet was dropped as a near-copy of refinecheck's `audit-baseline` test, and the formatting step, which could never fail, was removed.) | The step name says which. Ratchets fail when coverage drops, not just on errors. `Build demo/ programs` red means a stdlib, capability or language change broke a demo: `dune build --root . @demo/demo` reproduces it; fix the demo in the same PR. |
| `tree-sitter` | `scripts/check-tree-sitter.sh --self-test`, then the script: `tree-sitter-march/src` regenerates byte-identical with the pinned CLI, `tree-sitter test` corpus passes, every `.scm` under `tree-sitter-march/queries/` and `zed-march/languages/march/` compiles, and every `.march` under `stdlib/ test/ examples/ bench/ specs/lang/` parses without ERROR except those in `tree-sitter-march/known-failures.txt`. | A syntax change the grammar does not cover (extend `grammar.js`, or list the file with a todo), a grammar edit without `tree-sitter generate`, a stale known-failures entry, or a query that no longer matches the grammar. |
| `browser-repl` | `scripts/build-browser-repl.sh --out $RUNNER_TEMP/browser` builds the in-browser March from this commit (both js_of_ocaml bundles release-built, `march_stdlib.js`, the Tetris playground source, `tetris.mjs` and its runtimes), then `scripts/test-wasm-islands.sh` compiles March islands for `wasm32-unknown-unknown` and requires what they print and render to match the native build; `node scripts/browser-repl-smoke.js` loads that build (pinned REPL results, including on-demand module loading, the "not available in the browser" message and Int overflow; the live compiler must compile the Tetris source; a lemma whose body would abort never runs, compiled or in the REPL), and `node scripts/browser-repl-doc-sweep.js` runs every stdlib `march>` example through it, failures only as listed in its `EXPECTED_FAILURES`; `node scripts/check-doc-try-it.js` replays every "Try it" example on the committed `docs/docs/stdlib/` pages through it; `node scripts/cookbook-run-blocks-check.js` runs every cookbook and `coming-from-*` "run" block through it, each in a fresh session, failing on any error except blocks marked `<!-- repl:skip -->`. The committed copies in `docs/assets/` are bot-owned (`gen-browser-repl.yml` regenerates them after a merge) and are not compared. | A compiler, stdlib, `js/` or `runtime/*.mjs` change that breaks the browser REPL or the Tetris live compiler (a missing primitive, a stdlib module the browser list no longer loads, a value-printer regression, a capability or typecheck regression in the live compile). |
| `sanitize-gate (K/3)` | AddressSanitizer over the golden corpus, a curated native list, a curated `test/cap_conformance` list (caught panics under a frame) and the two-node sweep (`specs/lang/golden/sanitize.sh`). Guards RC/use-after-free bugs. Ubuntu only. Three shards: each sweeps a third of the two-node scenarios (`SANITIZE_TWO_NODE_SHARD=K/3`); shard 1 also runs golden + native + cap, the others set `SANITIZE_TWO_NODE_ONLY=1`. | A memory-safety bug even if every test passed. A two-node scenario that exits 3 is reported as SKIP with the scenario's own final log line (for example `protocol_evolve` says it is timing-bound under ASan); the skip is not a pass. On a Mac, reproduce in a Linux Docker container: ASAN binaries can hang on macOS hosts running endpoint security software. |
| `ocaml-build` | Ubuntu. Builds the compiler and oracle binaries once and uploads them for the jobs below. | A build break; everything downstream is skipped. |
| `property-tests (<shard>)` | QCheck property groups from `test/test_properties.ml`, split into three shards, on Linux. | Shrunk counterexample is in the log. |
| `macos-checks` | macOS: only the two property groups that shell out to the compiler (`oracle: record-update converged (unit)` and `cli: timings (unit)`; named explicitly, and the step fails if either is missing from `test_properties.exe list`), plus `@vault-scale`. The pure-OCaml groups run on the Linux `property-tests` shards only. Replaces five macOS jobs (ocaml-build, three property-tests shards, conformance). | A property counterexample on macOS (the log has it), or Vault's read scaling on the macOS runner. |
| `property-coverage` | Asserts the three shards together cover every property group, so a new group can't silently run nowhere. | Add the group to a shard's filter in `ci.yml`. |
| `property-oracle` × 2 | The differential oracle: ~1090 generated programs, interpreted vs compiled, outputs must match. Eight case lists, four running side by side on each runner (one list is one sequential process; one per runner left three cores idle). | An interpreter/compiler divergence; the log has the program. |
| `cross-linux-oracle` | Cross-compiles the golden corpus to linux/amd64 with `zig cc` and checks output is byte-identical to the native build. The oracle step takes about 20 minutes (1,181 s measured on main); its limit is 30. | A cross-compilation or target-flag regression. A step killed at "program 79 of 81" with no results matrix is the time limit, not a regression. |
| `determinism` | `scripts/determinism-oracle.sh`, `--corpus small` (~30 programs) on pull requests and `--corpus all` on pushes to `main`, where the ~1260-program corpus runs as four `--shard K/4` jobs (~320 programs, ~30 min each; two shards reached their 60-minute step limit in December 2026): every program in the IR-oracle corpus compiled with `--emit-llvm --dump-impl-hashes` under a cold and a warm private `$HOME`, from two cwds; the `.ll` and `.hashes` must be byte-identical across all four. Runs `--self-test` first (a perturbed stdlib copy must make it red). A last step, `--split 4`, builds the small corpus for real as four units under the same four conditions: the unit IR and the object-store keys must not depend on `$HOME` or cwd, a warm build must find every unit stored, and `MARCH_OBJECT_STORE_VERIFY=1` requires each stored object to be byte-identical to a fresh compile. | Compiler output depends on cache state or cwd (a fresh-name counter, Hashtbl order, or a cached-vs-fresh stdlib difference, cf. PRs #805/#807). The log names the program, the condition pair and the first differing line; rerun locally with `scripts/determinism-oracle.sh -w <dir>` and diff `out/<tag>/{1,2,3,4}.ll`. A red self-test means the oracle itself is broken. |
| `lazy-lower-gate` | `scripts/lazy-lower-gate.sh`: every program in the IR-oracle corpus (`test/native`, its `*/entry.march` multi-file fixtures with their `lib/`, `test/snapshots/src`, `bench`) compiled with `--emit-llvm` as is and with `--disable-pass lazy-lower`, same compiler, same HOME; the two `.ll` must be byte-identical and both runs must agree on whether it compiles. Lazy lowering must have engaged on at least 100 programs. Runs `--self-test` first (a real difference must make it red). | Lazy lowering of stdlib bodies (`Lower.lower_module ~lazy_bodies`, specs/progress/2026-11-26-lazy-stdlib-lowering.md) changed a program: a body lowered late saw state eager lowering did not (an alias, a scope, a module load), or missed a root or an edge (then the lazy compile fails at the pre-mono prune's tripwire). The log names the program and the first differing line; `scripts/lazy-lower-gate.sh -w DIR FILE` keeps both `.ll` under `DIR`. A red self-test means the gate itself is broken. |
| `refine-skip-gate` (three shards) | `scripts/refine-skip-gate.sh`: every program of `test/native` (and its `*/entry.march`), `test/snapshots/src`, `bench`, `test/cap_conformance`, `test/stdlib`, `test/refine/reflect`, `test/session`, `specs/lang/refine/reject`, `specs/lang/golden`, `specs/lang/types/{accept,reject}` and `test/errors` checked with `--check`, fresh HOME and cwd per run, as is and with `MARCH_REFINE_SKIP=0`; the output and exit code must be identical. The skip must have engaged on at least 100 programs per shard. Shard 1 runs `--self-test` first (forcing the skip on a refinement reject must make it red). Runs when `refine-agreement-gate` says the checker or the z3 pin changed. | The whole-pass refinement skip (`Refine_check.nothing_to_check`, specs/progress/2026-12-05-refine-skip-when-nothing-to-check.md) skipped a program that had something to check: a new kind of obligation, or a stdlib contract the decision does not see. The log names the program and the first differing lines; `scripts/refine-skip-gate.sh -w DIR FILE` keeps both outputs under `DIR`. A red self-test means the gate itself is broken. |
| `h2spec` (gate, one job) | HTTP/2 conformance: `scripts/h2spec.sh` compiles `test/h2spec/server.march` (a TLS listener offering `h2` and an HTTP/2-only cleartext port) and runs the pinned h2spec (version and SHA-256 in the script) with `--strict` over TLS and h2c; any failed case is red. Then `test/test_h2_floods.sh` attacks a server with each HTTP/2 flood (rapid reset, CONTINUATION, HPACK bomb, control frames, clients that never read) and checks its answer, its peak memory and that it still serves. Runs only when HTTP code changed: the gate reads the PR's files (on a push to `main`, the pushed range) and runs the job if any matches `runtime/march_{http,h2,hpack,tls}*`, `stdlib/http_server.march`, `stdlib/tls.march`, `test/h2spec/` or the script; a manual run always runs it. | The server broke an HTTP/2 rule. The log lists each failed case with its RFC section and what h2spec expected; the JUnit reports are uploaded as `h2spec-junit`. Reproduce with `scripts/h2spec.sh` (it downloads h2spec to `~/.cache/march-h2spec/`; `H2SPEC=PATH` uses your own). |
| `quic-tls` (h2spec's gate, one job) | The vendored ngtcp2 over OpenSSL: `scripts/quic-tls-test.sh` runs a QUIC client and server on a simulated lossy link (15 cases: loss, HelloRetryRequest, key update, resumption, early frees, garbage) with ngtcp2 built under ASAN and UBSan, then with the runtime's `free`/`realloc` defines. Runs when ngtcp2, the test or the script changed. On `ubuntu-26.04`: it needs OpenSSL 3.5. Then March's QUIC engine on it (`--engine`, `--fuzz`), and HTTP/3 on that (`--h3`; also runs when nghttp3 or the HTTP/2 connection code changed). | `scripts/quic-tls-test.sh --sanitize -- --only CASE --seed N` with the case and seed from the log. |
| `quic-march` (h2spec's gate, one job) | March programs over `Quic`: `scripts/quic-march-test.sh` compiles `test/quic/*.march` and runs them: every way of closing and every error, an echo server with 1,000 connections of 10 streams, idle connections (which must use no processor time), everything ending at once, and aioquic as the other end in both directions. Plain, then under ASAN and UBSan, then under TSAN. Also: a program without QUIC links none of it, and an OpenSSL older than 3.5 is a compile error. Then `HttpServer.http3`, plain and under ASAN and UBSan (`scripts/http3-test.sh`, `test/h3/`): requests, slow and failing handlers, a client that changes its port, timeouts, a first and a renewed certificate, stopping, `Alt-Svc`, and the cases of the HTTP/2 end-to-end suite. Then the pinned h3spec against the same server (`scripts/h3spec.sh`): every case must pass. It builds OpenSSL 3.5 (`scripts/install-openssl35.sh`, cached). Runs when the QUIC, HTTP or TLS runtime, `stdlib/quic.march`, `stdlib/http_server.march`, the scheduler, handles, UDP, `bin/stage_backend.ml` or `bin/static_link.ml` changed. | `scripts/install-openssl35.sh DIR`, then `MARCH_OPENSSL_PREFIX=DIR scripts/quic-march-test.sh` (`--sanitize`, `--tsan`; `QUIC_PYTHON` names a python with aioquic), or `scripts/http3-test.sh` the same way (`--sanitize`), or `scripts/h3spec.sh` (`H3SPEC=PATH` uses your own h3spec). |
| `refine-agreement` (gate, three platform legs, compare) | Cross-platform refinement agreement: on each tier-1 platform, with the pinned z3 (`z3.version`, built by `scripts/install-z3.sh` and cached), `scripts/refine-verdicts.sh` writes every refinement verdict of `test/native`, the conformance corpus and the stdlib sites; the compare job fails on any line that differs from linux-x86_64, or on a leg with fewer than 1000 verdicts. Runs on pushes to `main` and on PRs touching `lib/refine`, `lib/refinecheck`, `z3.version` or the two scripts (the gate decides). | A verdict that depends on the platform: same z3 version and rlimit, different answer. The diff names the fixture and site; run `scripts/refine-verdicts.sh <dir>` on two machines and diff `verdicts.txt`. A z3 cache miss on a leg is slow (a from-source build), not red. |

**What CI does not cover:** Linux arm64 (only built, by `build.yml`), Windows,
the tests quarantined out of `runtest` (run informationally by the nightly), and
`test/stdlib/test_properties.march` (run by the nightly, not per PR).

## `nightly.yml`

1. `gate` decides whether to run and which commit to build. It walks `CI`'s
   push runs on `main` newest first (`scripts/release-gate.sh --newest-green`,
   the code `release.yml`'s gate shares), skipping runs still in progress and
   cancelled ones. The first finished run decides: a failure means `main` is
   red and nothing runs; a success makes that commit the candidate. The candidate must also be newer
   than the rolling `nightly` tag (the last commit a nightly shipped). A manual
   run with `force: true` builds `main`'s HEAD and skips both checks.
2. `quarantined` (informational, never fails the run) runs every
   `*_quarantined` dune alias; all green is the cue to un-quarantine.
3. `stdlib-docs-smoke` checks the external `march_doc` generator still builds
   with this compiler.
4. `stdlib-properties` runs `test/stdlib/test_properties.march` (the
   `@test/stdlib-march-properties` alias, ~4 minutes, too slow for
   `runtest`). A red run is a real regression; it does not gate `publish`.
5. `fuzz-h2` and `fuzz-quic` fuzz the HTTP/2 codec and engine, and the QUIC engine, for ten minutes each
   (`scripts/fuzz-h2.sh 600`; the crashing input is uploaded). It does not gate
   `publish`.
6. `version` → `build` (via `build.yml`) → `publish` (GitHub prerelease +
   `nightly-manifest.json`, moves the `nightly` tag) → `prune` (keeps the last 30).

Every job checks out the commit `gate` picked.

## `perf-ab.yml`

One Linux job runs `scripts/perf-ab.sh` with the newest `v*` tag as A and
`main`'s HEAD as B (or any two refs, or a self-test, when dispatched) and puts
the table in the job summary and the `perf-ab` artifact
(`table.md`, `results.json` with every sample). It never runs per PR: timing
wants a quiet runner and the org's runner slots are shared. Absolute
milliseconds from a hosted VM mean nothing; the ratios are sound because both
arms are interleaved on the same VM. A red run means the comparison itself is
broken (a build failed, a benchmark crashed, the two arms printed different
answers); a regression only turns it red when dispatched with
`fail_on_regression`. Design: `specs/2026-10-30-perf-ab-runner-design.md`.

## `build.yml` and `release.yml`

`build.yml` produces `darwin-arm64`, `linux-x86_64` and `linux-aarch64`
archives. Both Linux legs build inside Alpine and are fully static (musl);
the job fails if a "static" binary has dynamic dependencies or won't run in a
bare container, and on every leg if the packaged compiler cannot compile and
run a program with only the archive's own runtime and stdlib (v0.5.0 shipped
archives missing `runtime/third_party/` because only `--version` was checked).
The packaged compiler also builds `libexec/forge-march`, the part of forge
written in March (`scripts/build-forge-march.sh`, static on Linux), and the
job fails if the packaged forge does not run it
(`scripts/check-forge-march.sh`, also in the bare containers).
`release.yml` calls it on a `v*` tag and publishes a release. Its `gate` job
runs first and `build` needs it: `scripts/release-gate.sh SHA` exits 0 only if
the tag's commit is on `main` and both `ci.yml` and `doc-lint.yml` have a
successful run of that exact commit. What counts:

- `push` runs on `main` and manual (`workflow_dispatch`) runs. A pull request's
  run tested a merge ref, not the commit.
- A cancelled run is no verdict. The newest run with a verdict decides, and a
  run still in progress is not a success.

So a tag on a red commit fails at `gate` and publishes nothing. A commit with
no verdict (its run was cancelled by the next merge, or it changed only
Markdown and `ci.yml` never started) also fails, and the job's log prints the
`gh workflow run` commands that give it one; when that run is green, re-run the
failed `gate` job. Run the script locally before pushing a tag to find out
first. `scripts/test-release-gate.sh` (run by `doc-lint.yml`) drives it against
a fake `gh`.

Run manually
(`gh workflow run release.yml -f tag=vX.Y.Z`), it rebuilds that existing tag's
sources with the current `build.yml` and replaces the release's archives and
checksums, leaving the notes, the tag and `latest` alone.

## Docs bots

The site (`march-lang.org`) is served by GitHub's own Jekyll over `docs/`, so
generated files must be committed. Three bots keep them fresh after a merge:
`gen-stdlib-docs.yml` (stdlib pages, on stdlib changes),
`sync-docs-search-index.yml` (search index, on any docs change) and
`gen-browser-repl.yml` (the in-browser REPL, live compiler and Tetris files under
`docs/assets/`, on compiler, stdlib or `js/` changes). A stdlib merge
usually fires all three.

`main` accepts no direct push, so all three open pull requests, with
`scripts/bot-pr.sh`: one branch each (`bot/stdlib-docs`, `bot/search-index`,
`bot/browser-repl`), and a newer run replaces the commit, so each bot has at most one
PR open. **Someone has to merge them**; the site changes when they do. A PR opened with `GITHUB_TOKEN` starts no
workflow, so the script passes the required checks itself through
`scripts/docs-only-checks.py`, which does so only when `ci.yml` ignores every changed
file. This needs Settings > Actions > General > "Allow GitHub Actions to create and
approve pull requests".

Each builds from the newest `main` when it starts, not from the commit that triggered it.
Merging a bot's PR while that bot is running can still leave its next PR with a conflict;
run the workflow again (Actions > Run workflow) to rebuild it.

Merge `bot/stdlib-docs` first: that merge makes the search index stale, and
`sync-docs-search-index.yml` then updates its PR to cover the new pages. `ci.yml`'s one
check on the stdlib pages (the "Try it" examples) runs in `gen-stdlib-docs.yml` instead,
before it proposes them.

Other PRs must not commit `docs/pagefind/`; `doc-lint` rejects it. PRs need not
regenerate the browser files. `deploy-pages.yml` is a
separate path that publishes to the external `march-language.github.io` repo.

## Running the same checks locally

`scripts/run-tests.sh` runs the alcotest suites (see `CLAUDE.md` for suite
names). It does not run the dune-rule tests (native goldens, C unit tests);
`dune runtest --root .` does. Conformance lanes are `dune build --root .
@types-check --force` and `@grammar-check --force` (without `--force` they can
be empty and still exit 0). The demos build with `dune build --root . @demo/demo`.
