# What the `Html.escape` proof does not cover

**Filed:** 2026-12-31, with `specs/progress/2026-12-31-html-escape-proved.md`.

1. **The specifications of the `~H` escapers rest on models and one definition.** Ten of the
   eleven escapers are specified in `stdlib/html.march` (the last five in
   `specs/progress/2026-12-31-js-css-escape-specified.md`). Not checked:
   - `browser_scheme`, the model of how a browser reads a scheme, against a real browser or the
     URL standard's test suite;
   - the decoders `js_decode`, `css_decode` and `url_decode`, against a browser;
   - `css_fn_listed`, the 33 function names a CSS value may call. It is the allowlist written
     out, and no law says it holds the right names. The test compares it with the C and OCaml
     lists on each name in nine forms.

   The escaper for a CSS `url(...)` in a `style` attribute (`MARCH_ESC_CSS_URL_ATTR`, id 11) came
   later and has no specification. It is the one of id 8 with `&` out of the kept bytes, and it
   should also say that no output byte starts a character reference other than `&amp;`.

   The one fault of the escapers themselves found while specifying them is fixed:
   `specs/progress/2026-12-31-css-escape-garbles-non-ascii.md`.

2. **No proof reaches the C or the OCaml escaper.** A `~H` hole runs
   `runtime/march_ctx_escape.c` or `lib/ctxesc/escape.ml`, and
   `test/native/h_escape_proved_spec.march` holds all ten to the specification on
   about 11,400 strings. A proof would need the hole to run March code, or the result of each hole to
   be checked as `Html.escape` checks its own. The check costs about 9 ns for each input byte
   that sits in a string with something to escape, which a template would pay on every hole.

3. **The fallback's conversion to a string is trusted.** `escape_checked` ends in
   `string_from_chars(List.map(..., byte_to_char))` when the checker refuses the first answer.
   The list is proved (`esc_back_is_esc`); that the conversion writes those bytes is not. The
   logic would need what `string_byte_at` reads from a built string.

4. **`string_byte_at` cannot be written directly in a predicate or as a lemma's argument.**
   The obligation is skipped (`not a measure or known predicate`; "could not be translated to
   SMT"). `stdlib/html.march` goes through `ghost pfn byte_at`. The reflected-body path reads
   the builtin (`Refine_reflect.builtin`); the predicate path (`Refine_check`, by
   `Reflect_state.int_pred_ops`) and the argument path do not.

5. **The JavaScript target has no `html_escape_ctx`.** A program that uses `~H` does not build
   with `--target js`. That is why `Html.escape` checks the answer of its own `replace_all`
   passes and not the runtime escaper's, which is three times faster on a short string.

6. **The check is slow for what it does.** Each `string_byte_at` is a call into the runtime, so
   the checker spends about 9 ns on each input byte. A builtin that compares a run of bytes
   would be faster, and would need its own meaning in the logic.
