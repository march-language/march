`[P3]` # The strict CSS escape garbles non-ASCII text

**Filed:** 2026-12-31, found while specifying the escaper
(`specs/progress/2026-12-31-js-css-escape-specified.md`).

`esc_css` (`runtime/march_ctx_escape.c`, `lib/ctxesc/escape.ml`) writes every byte that is not
plain as `\`, two hex digits and a space. A CSS escape names a code point, not a byte. So `é`
(the bytes `C3 A9`) becomes `\C3 \A9 `, which a browser reads as the two characters `Ã©`, and a
NUL byte becomes `\00 `, which a browser reads as U+FFFD.

This is safe: the output still holds no byte that is special in CSS or in an attribute. It is a
wrong result for an honest value such as `font-family: Noto Sans 日本語` or `content: "é"`
whenever the value is not of the safe shape (and a value with a non-ASCII byte never is).

`css_round_trip` in `stdlib/html.march` is stated on bytes and holds; it does not say that a
browser shows the same text.

**A fix.** Decode a well-formed UTF-8 sequence and write one escape for its code point (up to
six hex digits and the space), and keep the per-byte escape for bytes that are not part of one.
The specification (`cssx_cons`) and its checker then work on sequences, as `js_bytes` does for
the line separators.

## Fixed 2027-01-01

Differently from the fix above: bytes of 128 and up are kept as they are, in
`runtime/march_ctx_escape.c`, `lib/ctxesc/escape.ml` and the specification (`css_ident` in
`stdlib/html.march`).

- It is what the HTML and JS escapers already do with them, so no new assumption about the page's
  encoding.
- To CSS every non-ASCII character is a letter of an identifier. None of them ends a value, a
  string or a declaration.
- The escape still works on one byte at a time, so the grammar and round-trip lemmas hold with
  their proofs unchanged. And since the output holds the text itself, `css_round_trip` now does say
  that a browser shows the same text, except for a NUL (`\00 ` is read as U+FFFD; CSS has no way to
  write a NUL).

The bytes count as part of an identifier (`css_ident`), not only as plain. The safe shape looks up
the name in front of a `(`, and `évar(1)` must not pass as a call of the allowed `var`. It is
escaped strictly, as an unknown function.

Tests: `test/test_ctx_escape.c`, and eight more CSS cases and three verdicts in
`test/native/h_escape_proved_spec.march`. A planted bug in `test/test_refine_stdlib_list.ml`: a
checker that wants these bytes escaped breaks `cssx_escapes_sound`.
