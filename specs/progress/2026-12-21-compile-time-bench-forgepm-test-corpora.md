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
- **forgepm did not build**, so its recipes are unproven as programs. `forge build` of
  `/Users/80197052/code/forgepm` (`87e9e2c` plus uncommitted changes) stops in the check with
  five errors in dependencies: `cap_ceiling` in conduit `628913e` (three modules use
  `IO.Random` without `needs`), `call_not_a_request` in bastion `dd6146e` and depot 0.4.2. The
  script staged the project and its four dependencies, reported `forgepm/warm-up (forge
  build)` and exited 1. All three recipes do apply to forgepm's text (seven files).
- The forge path itself ran end to end on a scratch stand-in: a `forge new` app with a path
  dependency and files shaped like the three edit sites. All five scenarios, both drivers.
- Red checks: `--march /usr/bin/false`, an `add_test` recipe that inserts an unknown function,
  and an `edit_sig` recipe that does the same inside forge each exit 1 and name the scenario.

## Limits

- `march check` prints no stamps (`specs/todos/2026-12-21-march-check-has-no-timings.md`), so
  the check has wall, CPU and RSS only.
- The forge corpus's recipes are forgepm's; another project needs its own.
- `forge test` wall time includes running the tests.
