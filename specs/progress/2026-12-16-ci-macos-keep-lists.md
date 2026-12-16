# CI: macOS runs only the OS-sensitive part of the mixed suites

Was `specs/todos/2026-12-04-ci-macos-keep-lists.md`, left over from item A of
`specs/plans/2026-12-04-ci-time-cuts-plan.md` (whole-unit gates:
`specs/progress/2026-12-04-ci-macos-os-independent-work-to-linux.md`).

`test (macos-26, all)` took 66 minutes in its test step on `main` (run 49752356728):
about 21 compiling and running `test/native`, 26 with about ten suites three at a
time, and a 19-minute tail with only `run_stdlib` (1451 s) and `run_compiler`
(1038 s) running, one process each on a 3-core runner.

Under `MARCH_CI_SKIP_OS_INDEPENDENT=1` (that job only) these now keep only named
groups or cases. Everything still runs on Linux.

| Suite | Cases kept on macOS | What stays |
|---|---|---|
| `run_stdlib` | 211 of 952 | compiled and server/socket/TLS groups, files, zlib, OpenSSL, timers, vault, SIMD |
| `run_eval` | 20 of 315 | handles, `march test` CLI, signals, REPL |
| `run_dep_grants` | 11 of 74 | symlinks, native / `--jit` / REPL-JIT frames |
| `test_stdlib_march` | 17 of 92 | sockets, TLS, DNS, HTTP, processes, env, files, crypto |
| `test_z3_lookup` | 13 of 22 | lookup, probe, the mid-run crash |
| `test_build_check` | 9 of 50 | native `forge build` / `forge run`, 3 symlink cases |

- `Test_helpers.keep_os_sensitive` takes `~cases` for a group that mixes both kinds.
  An unknown group or case name is an error.
- `run_stdlib` uses `Test_helpers.run_groups`, and the macOS job sets
  `MARCH_TEST_PROCS=2`, so `run_compiler`, `run_codegen` and `run_stdlib` use a second
  core. `run_groups ~alone` runs the timed server and socket groups, and
  `adversarial-regressions` (already parallel inside), one at a time after the rest,
  as before. The Linux `rest` shard already set 2, so `run_stdlib` fans out there too.

- `run_groups` ends with every group's time and repeats the output of failed groups.
  dune cuts the middle out of a long action output, which hid a `resolver` failure on
  this PR's own run (`specs/todos/2026-12-16-flake-resolver-group-linux-compiler-shard.md`).

Not measured: the time saved. `run_stdlib` was not timed per group locally; the
job's log now prints each group's time. If one of the `alone` groups dominates,
that is the next thing to look at.
