`[P3]` cap-check coverage exempts `random_bytes` across the whole stdlib

Filed 2026-11-19 from the ocap phase 4 PR B fix-wave re-review.

`test/test_cap_check_coverage.ml` (around lines 160-162) reuses
`Io_ops_gen.shadowed_by_stdlib`, so a bare `random_bytes` call is exempt from the audit in
every stdlib file, not only inside `stdlib/crypto.march`. No other stdlib file calls it
today, but a future unchecked raw call would pass. The `Io_ops_gen` doc comment also still
gives the rationale "a user's call resolves to the stdlib fn", which is false: the raw
builtin is stdlib-only since PR B.

Also: the REPL-JIT typecheck path (`check_module_with_env` in
`lib/typecheck/typecheck.ml`) does not go through `check_module_core`, so it resets
neither `Json_dispatch` nor `stdlib_only_call_spans`; the comment saying a REPL fragment
is covered holds only for the interpreter REPL.

Done when the exemption is scoped to `crypto.march`, the doc comment is corrected, and
the REPL-JIT path resets the span table.

## Fixed 2026-12-15

- `test/test_cap_check_coverage.ml`: a new top-level `exempt_in file name` exempts `println`
  in every stdlib file but `random_bytes` only in `crypto.march`; a bare `random_bytes` in any
  other file is now audited like any checked builtin. The test fails if
  `Io_ops_gen.shadowed_by_stdlib` gains a name `exempt_in` does not handle, and
  "detects an unchecked call" checks the scoping (`string.march` is not exempt).
- `lib/typecheck/io_ops_gen.ml`: the `shadowed_by_stdlib` comment now gives the right reason
  for each name (`println` resolves to the Prelude fn; the raw `random_bytes` is stdlib-only,
  and inside `crypto.march` the bare name is Crypto's own fn).
- `lib/typecheck/typecheck.ml`: `check_module_with_env` (the REPL-JIT path) now resets
  `stdlib_only_call_spans` at the start of each check, as `check_module_core` does.
  `Json_dispatch` is left alone on this path: the interpreter reads it at run time, and a
  function an earlier fragment defined can still run in a later one.
