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

## Fix direction

One pipeline. Either `--check-json F1 F2 ...` builds the same combined program
`run_check_cmd` builds (and verifies fixes in it), or `march check` moves onto `compile`'s
path with every listed file loaded. The first keeps forge build's semantics, which are the
ones users see. Fix verification (`Fix_verify.verify_files`) then patches files in that one
program (the `--fix-verify-overlay` mechanism already exists) instead of a per-file entry.
Not done before 0.9.0: it is a restructuring of the check driver, not a quick fix.
