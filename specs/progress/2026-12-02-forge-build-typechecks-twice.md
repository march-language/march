# `forge build` runs its orphan check alongside the compile

**Filed:** 2026-12-02 (measured on forgepm in `specs/plans/incremental-codegen-cas-baseline-4.md`
§12). **Done:** 2026-12-02.

## The problem

For an app, `forge build` ran `march check` over every `lib/` file but the entry (so that orphan
modules, which the entry never imports and the compile never sees, don't rot), then
`march --compile` on the entry. On forgepm after a one-line edit that was ~16 s of check followed
by ~11-22 s of compile, one after the other.

## Options weighed

1. **One compiler process:** `march --compile ENTRY --check-also FILES`, typechecking the
   orphans with the entry and emitting only what the entry reaches. Rejected for now. `march check`
   and `--compile` are different front ends: check runs the typecheck-side capability ceiling and
   the syntactic panic ban and no refinement checks, ignores resolve errors and prints one-line
   diagnostics; compile turns that ceiling off, checks panics by proof, runs refinement checks,
   fails on resolve errors and renders rich diagnostics. Orphans in the compile would get a
   different set of diagnostics either way. The resolver prunes unreachable modules before
   typecheck, and the compile's capability and allocation-contract passes run after DCE rooted at
   `main`, so orphan functions would need their own lowering (most of what the check costs) or
   extra roots (which change mono naming in the emitted code). The stdlib-cache concern in the
   plan (`mod Forge.Seed` shadowing stdlib `Forge`) does not match the code: a dotted top-level
   name is the one string `"Forge.Seed"`, and the stdlib filter drops exact matches only.
2. **Run the two steps concurrently** (chosen, 2026-12-02): forge-only, the same two compiler
   commands, so the same diagnostics, binaries and caches by construction.

## The change (`forge/lib/cmd_build.ml`)

- `start_compile` launches the compile command in the background, stdout and stderr captured to
  files, writing into a staging directory `<build dir>/.forge-compile.<pid>/` (same basename).
  `check_all` runs meanwhile.
- Check fails → `cancel_compile` stops the compile (SIGTERM to the shell's children, then the
  shell), discards its output and staging: the build fails with "typecheck failed", prints
  exactly what the check printed, and the previous build output is untouched.
- Check passes → `finish_compile` waits, prints the compile's stdout then stderr (after the
  check's diagnostics, as before), with the staging path rewritten to the real output directory
  (the compiler prints `compiled <path>`), and on success moves every staged file
  (binary and sidecars: `.hcr_manifest`, `.schemas.json`, a JS runtime) into place. A failed
  compile also leaves the previous output untouched; before, it could leave a partial one.
- The steps that must succeed before the compile can start (FFI flags, which may build an
  `[ffi.rust]` crate, and npm for the JS target) now run before the check; if one fails, the check
  runs first as before, so a broken orphan is still reported ahead of an FFI or npm error.
- Staging directories of a forge that died mid-build (pid no longer running) are swept.

The compile's CAS key does not include the output path: a second build writing to another
staging directory hits the first one's entry (seen in the parity script's own runs).

## Correctness

`scripts/forge-build-parity.sh OLD_FORGE NEW_FORGE PROJECT...` copies each project twice and
builds each copy cold under a private `HOME` with one forge, then compares exit status, stderr
(normalised for colour, elapsed time and the scratch path) as text and as a multiset of
diagnostic lines, and whether a binary was left in place. `--self-test` checks that two identical
runs match and that a copy with one extra warning does not (green). forge at `origin/main` vs this
branch, all matching:

| project | exit | diagnostic lines |
|---|---|---|
| a scaffolded app with a warning in an orphan | 0 | 1 |
| a scaffolded app with a broken orphan | 1 | 1 |
| `demo_app/tetris` | 1 | 6 |
| `demo_app/tetris_logic` (lib) | 0 | 0 |
| `examples/lab_app` | 0 | 1 |
| `examples/topology_app` | 0 | 0 |
| `forge/test/fixtures/reconcile_app` | 0 | 0 |
| bastion 0.7.0, depot 0.4.0, conduit 0.2.0, march_doc `b02cd39` (libs) | 0 | 7 / 0 / 2 / 1 |
| forgepm `a7f7895` (compiler `69902fb8` + `ac317d9a`) | 0 | 34 |

The repo projects used the current compiler; bastion pins v0.8.0, and installing it made v0.8.0
the scratch `MARCH_HOME`'s global toolchain for the three libraries after it (both sides alike,
so still a like-for-like comparison).

## Measured (forgepm, same session, interleaved; load average ~30-40)

Compiler `69902fb8` + `ac317d9a` (current `main` rejects forgepm under ocap phase 8c, and so does
`3bd5c27a`'s first parent). Wall time, and each compiler call:

| `forge build` | before | after |
|---|---|---|
| one-line edit, run 1 | 27.89 s (check 16.1, compile 11.2) | 16.98 s (check 16.4, compile 11.2) |
| one-line edit, run 2 | 27.63 s (check 15.7, compile 11.4) | 17.38 s (check 16.9, compile 12.0) |
| one-line edit, run 3 | 27.15 s (check 15.6, compile 11.0) | 17.39 s (check 16.9, compile 11.7) |
| nothing changed | 16.27 / 16.88 s | 17.48 / 16.63 s |

The build now takes about as long as the longer of the two steps, here the check. A no-change
build is still the check's ~16 s; the check cache's warning fix
(`2026-12-02-forge-check-cache-needs-zero-warnings.md`) takes that to ~0.5 s. Peak memory is the
two processes' sum.

## Tests

`forge/test/test_build_check.ml` (its dune rule now also passes the staged runtime, for a real
native compile): with a `march` wrapper that holds `march check` for 3 s and logs start and end
times, an app build's compile starts before the check ends (red on the old forge: the compile
started 0.04 s after the check ended), the check's warning is printed, the compile's output names
the real path, the binary is in place and no staging is left; and a broken orphan fails with
"typecheck failed" while a previously built binary stays byte-identical even though the entry
changed.
