`[P3]` A control byte in a nested String is escaped differently by the interpreter.

Found 2026-12-16 (`specs/progress/2026-12-16-to-string-container-strings.md`).

A String printed inside a record, a constructor or (since 2026-12-16) a List / Option /
Result / tuple is quoted and escaped. `"`, `\`, `\n`, `\t` and `\r` agree on all three
backends. Any other control byte does not:

- interpreter: `March_errors.Test_report.quote` (`lib/errors/test_report.ml`) writes `\x01`,
  and has no `\b`.
- native: `cb_put_escaped` (`runtime/march_extras.c`) writes `\001`, and `\b` for byte 8.
- JS: `march_show_str` (`runtime/march_runtime.mjs`) matches native.

Pick one spelling and use it in all three (and in `tr_quote`, the assert report's quoting in
`runtime/march_runtime.c` and `march_runtime.mjs`, which must stay byte-identical with
`Test_report.quote`). Not checked by a test today: `test/native/show_container_strings.march`
only uses the escapes that agree.

## Resolution (2026-12-19)

One spelling, the interpreter's (`Test_report.quote`): `\"`, `\\`, `\n`, `\t`,
`\r`, and `\xNN` (two lowercase hex digits) for every other byte below 0x20 and
for 0x7f; no `\b`. Native `cb_put_escaped` (`runtime/march_extras.c`) and JS
`march_show_str` (`runtime/march_runtime.mjs`) now write it, and their stale
comments are fixed. `tr_quote` in both runtimes already matched. Pinned by
the nested-string rows of `test/native/string_builtin_parity.march`
(`Some("a\x00\x08\x1b\x7fb")` on all three backends).
