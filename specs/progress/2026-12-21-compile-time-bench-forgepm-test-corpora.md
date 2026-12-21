# compile-time-bench: `forgepm` and `test` corpora, per-call timing under forge (2026-12-21)

The preparation half of M1 in the compiler-speed plan
(`specs/plans/2026-12-21-compiler-speed-parallel-plan.md`): `scripts/compile-time-bench.sh` can
now re-baseline the two loops baseline-4 §11–§17 measured by hand. No baseline was collected;
that is `specs/todos/2026-12-21-compile-time-baseline-5.md`.

## What the script gained

- **`--corpus test`**: `test/stdlib/test_dataframe.march` under `--compile --test`, scenarios
  cold, warm, comment, `rename_test` (the first test's name string) and `add_test` (one new
  test in the `empty` describe block). It reuses `run_corpus`; a caller now sets
  `CORPUS_SCENARIOS` to replace the default comment/leaf/sig/field set.
- **`--corpus forgepm --forgepm-dir DIR`** (`--deps-from DIR`, `--scenarios a,b,...`): drives
  `forge build` and `forge test`. DIR is copied, never edited: the project and its `path =`
  dependencies are mirrored at their absolute paths under the work dir (so `../dep` still
  resolves), and every package `forge.lock` names is copied from `~/.march/cas/deps/<name>/<coord>`
  into the private `HOME`. The copy drops `.march-version`, and forge runs with `FORGE_OFFLINE=1`.
- **The logging `march`**, first on `PATH`: one Python file in the work dir, installed as
  `bin/march`. It times each compiler call, records exit status, CPU and peak RSS, adds
  `--timings` to a compile, and strips the stamps from the stderr forge reads.
- **Scenarios** `cold`, `noop`, `edit_body`, `edit_sig`, `edit_type`, each under both drivers.
  The loop is run, then scenario, then driver, so build and test and the edit kinds share the
  machine's drift. Each timed edit uses a new `k`, so it is a fresh miss; the touched files are
  restored from a pristine copy afterwards; `noop` is preceded by one untimed build of the
  pristine tree.
- **TSV**: six columns after `post_opt_ms`: `driver`, `step`, `rc`, `start_ms`, `rss_kb`,
  `stamps`. A forge command writes a `total` row and one row per compiler call. Direct
  compiles fill `driver=march`, `step=compile`, and now carry their raw stamps too.
- **Summary**: a table per forge corpus, and one line per corpus saying which of check and
  compile was longer (median over `forge build` runs after an edit of each run's difference).
- **Exit status**: an `EXIT` trap names every scenario whose row is `fail`, every corpus that
  never reached its `warm` rows, and every staging or recipe failure, and exits 1.
  `forge test` with a red suite but a successful compile is `tests-fail`, not a failed build.

## Edit sites in forgepm

| scenario | site | edit |
|---|---|---|
| `edit_body` | `reserved_names()` in `lib/forgepm/packages/name_policy.march` | one more string literal in the returned list |
| `edit_sig` | `is_reserved` in the same file | gains a parameter its body uses; every `NamePolicy.is_reserved(ARG)` caller passes `k` (three files in `lib/`, `test/name_policy_test.march`) |
| `edit_type` | `type Email` in `lib/forgepm/mail/email.march` | gains `bench_f<k> : Int`, set at its two construction sites (`Email.new`, the literal in `lib/forgepm/mail/email_json.march`) |

`edit_sig` first added an unused `_bench` parameter. On the stand-in project that compiled to
the pristine program's TIR (a `tir-hit`): the function is inlined and the argument dropped. The
body now reads `String.byte_size(name) + bench > 0 && ...`, which is always true and survives.

## What ran, and what did not

Compiler and forge from `main` at `3d2ea5ac5`, `--opt 0`, load average 55–115.

- `small`, `topology`, `test`: three runs each, exit 0.
- **forgepm**, first attempt: `/Users/80197052/code/forgepm` was a stale checkout (`87e9e2c`
  plus uncommitted changes) whose dependencies `main` rejects; the script staged it, reported
  `forgepm/warm-up (forge build)` and exited 1. That is the failure path working.
- **forgepm at `e91544d`** (its `main`, a detached worktree; bastion `8be09b6`, conduit
  `a15cea4`, depot 0.9.0, march_doc `6835539`, the beacon packages and silo from the registry
  cache): all five scenarios under both drivers, one run, exit 0, `MARCH_ENV=test`, load
  average 15–63 on 14 cores. `edit_body`, `edit_sig` and `edit_type` each compile and each
  compile is a `miss`; `noop` is a `src-hit`. Not a baseline (one run per cell, loaded machine):

  | scenario | driver | forge | check | compile | other | front / tir / back |
  |---|---|---|---|---|---|---|
  | cold | build | 48.3 s | 34.4 s | 47.9 s | | 21.7 / 8.2 / 17.0 |
  | cold | test | 136.5 s | | 62.7 s | | 33.5 / 7.1 / 21.6 |
  | edit_body | build | 38.7 s | 34.0 s | 38.2 s | | 18.2 / 8.3 / 11.1 |
  | edit_body | test | 119.3 s | | 44.6 s | 37.6 s | 27.6 / 6.6 / 10.0 |
  | edit_sig | build | 39.5 s | 35.1 s | 38.9 s | | 18.0 / 8.2 / 12.0 |
  | edit_sig | test | 125.6 s | | 47.1 s | | 29.4 / 7.3 / 9.9 |
  | edit_type | build | 52.5 s | 50.6 s | 51.3 s | | 24.4 / 10.4 / 15.4 |
  | edit_type | test | 340.6 s | | 57.8 s | | 35.1 / 8.4 / 13.6 |
  | noop | build | 0.8 s | | 0.27 s | | |
  | noop | test | 115.2 s | | 0.20 s | 65.4 s | |

  `forgepm: check vs compile: compile is longer than check by 3803 ms (check 35071 ms, compile
  38874 ms; medians of 3 forge build runs after an edit)`. In the three `forge build` edit
  compiles the front end is 46–48% of the stamped time, TIR 20–22%, the back end 30–32%.
  Peak RSS: check about 0.9 GB, compile about 2.7 GB.
- **`forge test` is mostly not the compile.** A no-change `forge test` took 115 s with a
  0.2 s compile: two `march --check --lemma-test` calls took 65 s and running the 986 tests
  most of the rest. After that run the script gained an `other` row per forge command (the
  summed wall of forge's remaining compiler calls); the `other` figures above come from
  replaying that run's logs.
- The forge path itself ran end to end on a scratch stand-in: a `forge new` app with a path
  dependency and files shaped like the three edit sites. All five scenarios, both drivers.
- Red checks: `--march /usr/bin/false`, an `add_test` recipe that inserts an unknown function,
  and an `edit_sig` recipe that does the same inside forge each exit 1 and name the scenario.

## Limits

- `march check` prints no stamps (`specs/todos/2026-12-21-march-check-has-no-timings.md`), so
  the check has wall, CPU and RSS only.
- The forge corpus's recipes are forgepm's; another project needs its own.
- `forge test` wall time includes its lemma-test and parity compiler calls (the `other` row)
  and running the tests, which need `MARCH_ENV=test` and forgepm's local Postgres database.
