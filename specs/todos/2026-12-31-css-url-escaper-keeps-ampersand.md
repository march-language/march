`[P1]` # The CSS `url(...)` escaper keeps `&`, so a character reference breaks out in a `style` attribute

**Filed:** 2026-12-31, found while specifying the escaper
(`specs/progress/2026-12-31-js-css-escape-specified.md`).

`esc_css_url` (`runtime/march_ctx_escape.c`) and `Escape.css_url` (`lib/ctxesc/escape.ml`)
percent-encode `(`, `)`, quotes, `\` and spaces, and keep `&`, `#` and `;` as URL structure.
That is right in a `<style>` element. In a `style` attribute the browser decodes character
references before the CSS parser sees the text, so a value can write any byte it likes.

```march
let u = "x&#41;;position:fixed;top:0"
~H"<div style=\"background:url(${u})\">x</div>"
```

writes `<div style="background:url(x&#41;;position:fixed;top:0)">`. Chromium reads the attribute
as `background:url(x);position:fixed;top:0)` and the element has `position: fixed`: the value
closed the `url(` and wrote a declaration. The quoted form breaks the same way with
`x&#39;&#41;;position:fixed;top:0;x:url(&#39;`.

The scheme test is passed the same way: `javascript&#58;alert(1)` is not scheme-shaped (the `&`
ends the prefix), so it is treated as a relative reference, and the CSS parser receives
`javascript:alert%281%29`. No current browser runs `javascript:` from CSS.

The compiled and the interpreted escaper agree, so no existing test shows it.
`specs/security/README.md` says a hole here must be safe as an HTML attribute value; the
context table rejects a literal `&` in the scheme position of the template but not one that
arrives in the value.

**A fix.** The escaper does not know whether it is in an attribute or a `<style>` element
(one id, `MARCH_ESC_CSS_URL`, serves both). Either percent-encode `&` in both (`%26` is what a
query separator inside a CSS URL in an attribute should have been written as `&amp;` for
anyway, but this changes `?a=1&b=2` in a `<style>` element), or split the id so that the
attribute form writes `&amp;`. Then add the law to `stdlib/html.march`: with `&` out of
`css_url_safe`, `cu_bytes_are_safe` already says no output byte starts a character reference.
The line `css url: \`x&#41;\` is written as:` in `test/native/h_escape_proved_spec.expected`
pins today's output and will change.
