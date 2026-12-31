# What the `Html.escape` proof does not cover

**Filed:** 2026-12-31, with `specs/progress/2026-12-31-html-escape-proved.md`.

1. **Six of the ten `~H` contexts have no specification.** `stdlib/html.march` specifies the
   element-content, attribute-value, URL-component and URL-path escapers (ids 0, 1, 2, 10). The
   others are tested (`test/test_ctxesc.ml`, `test/test_ctx_escape.c`) and not specified:
   - Whole URL and CSS `url()` (ids 3, 8): the scheme allowlist. The law worth proving is that
     a value the escaper lets through has no scheme a browser would read outside the list. It
     needs a model of how a browser finds the scheme (which bytes it strips first). After the
     scheme test, id 3 is the attribute escaper, which is specified, and id 8 is a second
     percent-encoder with a wider set of bytes kept.
   - JS string and JS expression (ids 5, 9): one byte at a time except U+2028 and U+2029, which
     are three bytes each, so the grammar has to follow a raw `E2 80` across two bytes.
   - CSS value and declaration (ids 4, 7): the safe-shape test with its function allowlist.
     The largest: 33 names, and nested parentheses.

2. **No proof reaches the C or the OCaml escaper.** A `~H` hole runs
   `runtime/march_ctx_escape.c` or `lib/ctxesc/escape.ml`, and
   `test/native/h_escape_proved_spec.march` holds ids 0, 1, 2 and 10 to the specification on
   about 6,350 strings. A proof would need the hole to run March code, or the result of each hole to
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
