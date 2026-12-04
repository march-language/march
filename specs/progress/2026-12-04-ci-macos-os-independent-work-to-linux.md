# CI: OS-independent work moves off the macOS runners (2026-12-04)

Items A (whole-suite part), B and C of `specs/plans/2026-12-04-ci-time-cuts-plan.md`. The
account has 5 macOS runners shared by all PRs, and the macOS `test` job is CPU-bound on a
3-core runner, so it only gets shorter by doing less. Everything below still runs on Linux;
only the macOS copy stops. No CHANGELOG entry (internal).

## C. `macos-checks`: two property groups, not all

`ci.yml` `macos-checks` "Property tests" ran every group of `test_properties.exe` except the
oracle (39 cases). It now runs `oracle: record-update converged (unit)` and
`cli: timings (unit)` only, by exact name; the step fails if either is missing from
`test_properties.exe list`. Checked in `test/test_properties.ml`: besides the oracle group
(`oracle_check`, Linux-only in `property-oracle`), those two are the only users of the march
binary (`march_bin_opt`); every other group is pure QCheck over OCaml code and still runs on
the Linux `property-tests` shards. Lost: a second random sample of the pure groups on macOS.
`@vault-scale` is unchanged.

## A. Whole units skipped under `MARCH_CI_SKIP_OS_INDEPENDENT=1`

Gated with `(<> %{env:MARCH_CI_SKIP_OS_INDEPENDENT=} 1)` in `enabled_if`, as `run_captures`
already was:

- the 52 diff rules of the `--target js` pipeline in `test/dune` (march to JS, then node; the
  compile and node rules are only built on demand, so gating the diff rule drops all three),
  including `js_byte_view_cache`, which runs node on a fixture only;
- `test_emit_core_ast` (front-end JSON from `--emit-core-ast`);
- `test_entry_rule` and `test_hcr_manifest_diff` in `forge/test/dune`. Both compile natively
  and link a `.so`, but what they assert (which file is the entry; which functions a one-line
  edit flags; sidecar restore from the CAS) does not depend on the OS. The native compile and
  link stay covered on macOS by `test/native`, run_compiler's `hcr_closure_codegen` and
  `hcr stdlib actors` groups, and the `upgrade-from` cases kept there.

Left on macOS on purpose: `run_dep_grants`. Its cases create symlinks out of a granted root and
compare real paths through macOS's `/tmp` -> `/private/tmp` alias, and several compile and run
natively. Gating it needs a keep-list (the symlink and native cases stay), which is part of
the keep-list work not done here (`run_eval`, `test_stdlib_march`, `test_z3_lookup`,
`test_build_check`).

## B. `upgrade-from`: 4 of 7 cases on macOS

`forge/test/run_cases_parallel.sh` reads an optional `MARCH_CASES_SKIP` (one case description
per line). `EXE list` truncates descriptions, so an entry matches by prefix against the listed
text; an entry that matches no case, or more than one, exits 2; every skipped case is printed
and the summary line counts them. `forge/test/dune` has a second `runtest` rule, enabled only
under `MARCH_CI_SKIP_OS_INDEPENDENT=1`, that sets it. macOS keeps `a clean upgrade`, the
task-spawn case, the in-cluster control-plane case and the quick refusal; it skips the entry
module's own top-level functions, `drops messages` (also a filed flake) and `migrate_msg`
(run_stdlib's "HCR migrate_msg" still runs on macOS). Linux runs all 7.

## Verification

Gated rules were checked by retargeting them to a scratch alias: with the variable set nothing
ran (0.14 s), unset the same rules ran and passed. The macOS `upgrade-from` rule printed the 3
skipped cases and ran the 4 others; a bogus or ambiguous entry exits 2. Saving to be read off
CI (plan estimate: A ~6 and B 3-5 and C 3-4 macOS minutes per run); compare the macOS `Test`
and `macos-checks` steps against the last 5 main runs.
