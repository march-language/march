# Multi-file `--check-json` and `march check FILES` report different errors

`forge build` on a library checks it with `march check F1 F2 ...` (`forge/lib/cmd_build.ml`
`check_all`); `forge fix` asks `march --check-json F1 F2 ...`. They are two different
pipelines in `bin/main.ml`:

- `march check` (`run_check_cmd`) parses every listed file, resolves each one's imports,
  dedups modules by name and typechecks ONE combined program.
- `--check-json F1 F2 ...` (`compile` with `check_json_files`) checks the program the entry
  F1 loads; a listed file that program did not load gets its own single-file run
  (`Fix_verify.single_file_lines`), with itself as the entry.

So what is reported depends on the entry: a module checked alone (no sibling that uses it,
another set of loaded modules) gets other diagnostics than in the combined program.

## Repro (bastion main a002723, march main b70c984 + PR for the cross-file capture fix)

```bash
# MARCH_LIB_PATH=<depot 0.4.1>/lib:<bastion>/lib, from the bastion root
march check $(find lib -name '*.march' | sort)
MARCH_FIX_VERIFY=0 march --check-json lib/bastion.march <the other files>
```

- Both: the forge-task `main`s exceeding their `needs` (`lib/forge/depot_{migrate,
  migrations,reset,rollback}.march`), but under different codes: `cap_bound` (10) from
  `march check`, `cap_grant_exceeded` (10) from `--check-json`.
- Only `--check-json`: `unknown_qualified_name` x10 in `lib/channels/channel_server.march`,
  `capture_exceeds_signature` (line 103) and `capture_into_pure` (line 109) in
  `lib/testing/test_channel.march` (the "~3 errors around ChannelConn / test_channel").
  These files are not loaded from `lib/bastion.march`, so each is checked alone.
- Neither reported a nested-module `capture_unlisted_call` with `Flash.FlashGroup.render`'s
  result `needs c` removed, so the original "missed in nested modules" case did not
  reproduce on this compiler. Re-test it before treating it as part of this.

## Root causes (investigated 2026-12-05, bastion main 35c2f17)

The differences above have four separate causes; in three, `forge build` is the one missing
real errors:

1. **`forge build` never checks `lib/**/test_*.march`.** `Cmd_build.is_test_file` drops them
   from the library check, but bastion's `lib/testing/test_*.march` are shipped helper modules
   (`Bastion.Test.Channel`, ...), not tests. `TestChannel.intercept : () -> ()` returns a closure
   reaching `IO` (`capture_exceeds_signature`): real, and only `--check-json` (which checks the
   file) reports it.
2. **A package and its dependency both define `CmdDepot`.** bastion's `lib/runtime/cmd_depot.march`
   is a 32-line stub; depot's `lib/forge/cmd_depot.march` the real one. `run_check_cmd`'s dedup
   keeps whichever DMod comes first, silently: in forge's file order the stub, so the task
   `main`s in `lib/forge/depot_*.march` look clean; with the real one their
   `needs IO.Console, IO.Process` is too narrow (`IO.Clock`, `IO.FileRead`, `IO.FileWrite`).
   Same finding, two codes: `cap_bound` (typecheck) and `cap_grant_exceeded` (compile path).
3. **A type path resolves through an unimported module only when that module is loaded.**
   `channel_server.march` writes `Channel.ChannelConn` with no alias to `Bastion.Channel`. With
   `App.Channel` in the program, `Channel.Conn` (a type) resolves to it; a value path
   (`Channel.make`) never does; with it not loaded, `Channel` is the stdlib's and the check fails
   (the 10 `unknown_qualified_name`).
4. **A typecheck error hides the TIR-side capture checks** (by design, both pipelines): with the
   `cap_bound`s present, `march check` never reached `intercept`'s error.

Fixes these suggest, separate from unifying the pipelines: a hard error for a module name
defined both by a package and by its dependency; checking `lib/**/test_*.march` in a library
(they are library code there); type and value paths resolved by one rule.

## Fix direction

One pipeline. Either `--check-json F1 F2 ...` builds the same combined program
`run_check_cmd` builds (and verifies fixes in it), or `march check` moves onto `compile`'s
path with every listed file loaded. The first keeps forge build's semantics, which are the
ones users see. Fix verification (`Fix_verify.verify_files`) then patches files in that one
program (the `--fix-verify-overlay` mechanism already exists) instead of a per-file entry.
Not done before 0.9.0: it is a restructuring of the check driver, not a quick fix.

## Re-checked 2026-12-16

Causes 2, 3 and 4 confirmed by running on e591fe34f. Corrections and additions:

- **Missing above: `march check` runs no refinement passes.** Filed as
  2026-12-16-march-check-runs-no-refinement-checks.md. It also drops hints, fixes, cascade
  suppression and desugar errors, and stops at the first file that does not parse.
- **Cause 2:** under dependency grants `march check` now reports `dep_module_conflict`
  (1d33ddf17); without grants it is still silent. `--check-json` has the same hole: the resolver
  records a dropped duplicate's file as loaded, so neither command checks it.
- **Cause 2, the two codes:** both `cap_bound` and `cap_grant_exceeded` are typecheck checks; the
  difference is a nested against a top-level `main`.
- **Cause 4:** capture analysis is typecheck-side, gated on any error in the whole program.
- **Cause 1:** `forge fix` uses the same file list, so it skips `test_*.march` too.
- **The nested-module `capture_unlisted_call` case** still does not reproduce; an unrelated error
  hiding capture findings program-wide (cause 4) is the likely explanation.
- **"The overlay mechanism already exists"** holds only for resolver reads; listed files are read
  by another function.

Eight ordered PRs: specs/plans/2026-12-16-large-unblocked-bugs-plan.md, section 9.
