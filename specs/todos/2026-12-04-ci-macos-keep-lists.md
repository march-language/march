# CI: macOS keep-lists for the suites that mix OS-sensitive and OS-independent groups

Left over from item A of `specs/plans/2026-12-04-ci-time-cuts-plan.md`; whole-unit gates landed
in `specs/progress/2026-12-04-ci-macos-os-independent-work-to-linux.md`.

Under `MARCH_CI_SKIP_OS_INDEPENDENT=1` keep only the OS-sensitive groups of:

- `run_dep_grants` (`test/dune`): keep the symlink cases (`membership_symlink`,
  `membership_symlink_escape`, "a symlink out of a granted root is refused") and the native
  compile-and-run cases; drop the rest. Not gated whole because those cases compare real paths
  through macOS's `/tmp` -> `/private/tmp` alias.
- `run_eval`: the signal-watch group and the `march repl` / `march test` subprocess cases.
- `test_stdlib_march`: the socket / websocket / channel_socket files.
- `test_z3_lookup`: `lookup`, `probe`.
- `test_build_check` (forge): "forge build", "forge run" (FFI), the 3 symlink cases.

Every keep-list must fail on an unknown group name (`Test_helpers.keep_os_sensitive` does).
Estimated saving: ~10 macOS minutes per run.
