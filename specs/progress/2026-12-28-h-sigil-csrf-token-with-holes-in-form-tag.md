# `~H` CSRF token when the `<form>` tag contains holes

`~H` injects `CSRF.tag_string(conn)` after each mutating `<form>` tag when `conn` is in scope. For
`<form method="post" action="/reset/${token}">` it silently did not.

**Cause.** `csrf_form_close_pos` (`lib/desugar/desugar.ml`) looked for `<form`, the method and the closing `>`
in one string literal, and `inject_csrf_tokens` called it on one literal at a time. A hole splits the tag into
several literals, none of which holds all three.

**Fix.** `scan_csrf_forms` reads the whole template as one text, with one placeholder byte per hole, and parses
the tag's attributes as the HTML tokenizer does. `inject_csrf_tokens` maps each form's `>` back to its literal
and splits there. The scan looks for `<form` everywhere, scripts and comments included, and resumes right after
each one: a token injected where markup cannot go is a compile error, while a form that is missed is silent.

**Method in a hole.** Inject, and warn (`csrf_method_unknown`). A missing token leaves a POST form unprotected;
an extra one leaks the token into the URL if the method turns out to be GET, hence the warning. An explicit
token in the form settles it: no injection, no warning. A compile error would break templates that work, and a
run-time test would need the hole's value bound outside the template.

**Found on the way, fixed here.**

- `${CSRF.tag_string(conn)}` in a form suppressed the injection and was then HTML-escaped, so the form had no
  token. The old test used the stub token `[TOK]`, in which nothing needs escaping. The hole now becomes the
  same raw fragment as the injected call.
- A token call in an attribute value counted as the form's token. It must now be in element content, or in a
  script's string.
- `<formdata` ended the search for the author's own token; `>` in a quoted value ended the tag;
  `method = "post"` was not seen; `data-method="post"` was taken for `method`.

**Found, not fixed.** `process_island_tags` has the same one-literal limit: it sees `<island` only at the start
of a literal and drops the rest of a literal after the tag's `/>`, including any `<form>` there.

Tests: `h_csrf_hole_in_form_tag` in `test/test_compiler.ml`, `test/native/h_sigil_csrf_fragment.march`
(compiled), and golden diagnostics for `csrf_method_unknown`, `redundant_csrf_token` and
`template_fragment_position`.
