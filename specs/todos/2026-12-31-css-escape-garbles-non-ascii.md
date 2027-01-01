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
