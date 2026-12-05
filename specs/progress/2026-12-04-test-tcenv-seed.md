# Seed the stdlib type-environment cache into fresh test HOMEs

`test/test_helpers.ml` gains `seed_tcenv_cache home`, the sibling of `seed_vc_cache`.
The compiler caches the stdlib's parsed AST and typechecked environment under
`$HOME/.cache/march` (`bin/main.ml` `get_stdlib_tc_env`: `stdlib_tcenv_cli_<compiler build
id>_<stdlib identity>.bin`, `stdlib_ast_*.bin`). A test that runs the compiler in a private,
empty HOME rebuilt both on its first invocation: `march --check` of a small program measured
1.7 s with a warm HOME and 3.9 s with an empty one.

## How it works

- Once per test process, `--check` of an empty module is run by the compiler under test in a
  private dir and HOME; its `.cache/march` is kept as the seed (removed at exit). What a test
  receives is therefore exactly what a cold run of that compiler would have written.
- `seed_tcenv_cache home` copies the seed's files into `home/.cache/march`, never overwriting.
- The compiler still decides whether to use a file. Both names embed the compiler build id and
  the stdlib identity, so a seed for another compiler or another stdlib (a test pointing
  `MARCH_STDLIB` elsewhere) is not found and the run goes cold. Nothing is trusted.
- `MARCH_TEST_TCENV_SEED=0` turns it off.

## Converted

`test/test_refinecheck.ml`: `run_cli`, `run_cli_in` (96 call sites, all with `HOME=<project dir>`)
and `run_march_on_env` whenever its env sets `HOME` (the HCR sidecar cases, the audit sweep).

## Left alone, with reasons

- `test/run_captures` (captures suite): already ONE shared HOME (`Test_captures.work_dir`)
  for the whole process, so the tcenv is built once per process, not per case. Seeding it was
  tried and measured: 617 s off vs 631 s on (noise). Its ~1.5 s per `march --check`
  is not the tcenv: with a warm HOME `--check --timings` shows infer 0.3 s and the refine pass
  ~1.0 s. Left unconverted.
- `test_dep_grants`, `test_jit`, `run_cap_conformance`, `test_refine_{lemma,reflect,unfold}`,
  `test_offline`: one private HOME per run (or per file), cold once. Nothing to save.
- `forge/test/*`: separate harness, redirects HOME for forge/CAS behaviour, and several cases
  assert on HOME contents.
- `test_stdlib_suite` fresh-HOME compiles (HCR fixtures, ~20 cases): each `--compile` costs
  ~17 s, dominated by clang and the runtime-object cache that a fresh HOME also rebuilds;
  the tcenv is ~2 s of that. Under the 20 s threshold overall.
- `test_tcenv_cli_cache`: tests the cache itself; must stay cold.

## Measurements (4 cores, same machine, `MARCH_TEST_PROCS=4`)

| suite | seed off | seed on |
|---|---|---|
| `test_refinecheck` (227 groups, 2726 tests) | 2792 s wall, 6904 s user | 1753 s wall, 6044 s user |
| `run_captures` (192 tests; not converted in the end) | 617 s | 631 s |

Read the user (CPU) times, not the wall times: the seed-off run overlapped other test runs on
the same machine and the seed-on run did not, so the wall drop (-37%) overstates the gain. CPU
time fell 12% (6904 s to 6044 s). In CI the refinecheck shard runs alone on its runner, so
expect roughly that share of its Test step, which is the step that keeps hitting its 75-minute
limit (`specs/todos/2026-12-04-ci-step-timeouts-near-limit.md`).

## Seeded and unseeded agree

- `test_refinecheck`: the per-test `[OK]`/`[FAIL]` lines of the two runs are identical (2726
  results, `diff` empty). Both runs show the same 6 failing groups (infer-apply, session-theory,
  reflect-stdlib-list, pred-names, reflect-stdlib-sweep, infer-cli), which therefore predate
  this change and are not caused by it; they are unrelated to the cache and not fixed here.
- Direct: `--check` (rejecting and accepting program), `--emit-core-ast`, `--emit-llvm` and
  `--dump-captures` under a cold HOME and a seeded HOME produce byte-identical output and exit
  codes, and the seeded run creates no new cache file.
