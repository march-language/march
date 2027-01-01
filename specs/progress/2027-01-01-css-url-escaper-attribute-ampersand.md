# `~H`: a `url(...)` hole in a `style` attribute could write CSS through a character reference

**Done:** 2027-01-01. Found on 2026-12-31 while the CSS `url()` escaper was being specified
(the specification work is a separate change).

## The bug

```march
let u = "x&#41;;position:fixed;top:0"
~H"<div style=\"background:url(${u})\">x</div>"
```

rendered `<div style="background:url(x&#41;;position:fixed;top:0)">`. A browser decodes the
character references of an attribute value before it parses the CSS, so the style was
`background:url(x);position:fixed;top:0)`: the value had closed the `url(` and written a
declaration. In Chromium the element was `position: fixed`. The quoted form broke the same
way (`x&#39;&#41;;…`), and the scheme test could be passed with `javascript&#58;…`, which no
current browser runs from CSS.

It was CSS injection by an untrusted value, not script execution. Compiled and interpreted
programs agreed, so no parity test showed it. The template side already knew the rule: a
literal `&` in the scheme position of a `url(` is a compile error, because a reference can
decode to `:`. The value side did not.

## Why

One escaper, `css_url`, served both a `style` attribute and a `<style>` body. It percent-encodes
what is structural in CSS and keeps `&`, which is URL structure. That is right in a `<style>`
body, where nothing is decoded, and wrong in an attribute.

## The fix

A second escaper for the attribute, chosen at compile time like every other:

| | id | `&` |
|---|---|---|
| `css_url` (`EscCssUrl`, `MARCH_ESC_CSS_URL`) | 8 | kept: a `<style>` body |
| `css_url_attr` (`EscCssUrlAttr`, `MARCH_ESC_CSS_URL_ATTR`) | 11 | `&amp;`: a `style` attribute |

`lib/ctxesc/automaton.ml` picks `EscCssUrlAttr` for the five `cssurl…` positions when the state
is an attribute value. `lib/ctxesc/escape.ml` (the interpreter) and `runtime/march_ctx_escape.c`
(compiled programs) write `&` as `&amp;` there and are otherwise the escaper they were.

`&amp;` decodes back to `&`, so a URL with a query string still means what it said
(`url(/a.png?v=2&x=1)` is written `url(/a.png?v=2&amp;x=1)`), and any other reference a value
spells stays text. Percent-encoding `&` in both positions would have needed no new id, and was
rejected: `%26` is data, so `?v=2&x=1` would become one parameter.

The output of a `url(...)` hole in a `<style>` body does not change. The output in a `style`
attribute changes only for values that hold `&`.

## Tests

- `test/test_ctx_escape.c`: the C escaper, eleven new expectations (the three exploit shapes,
  a named reference, a query string, a relative path, `javascript:`, and that the body form
  still keeps `&`). The id table there gains the new id.
- `test/test_ctxesc.ml`, "a value's character reference cannot leave url( in a style
  attribute": thirteen values through the OCaml escaper, decoded the way an attribute is; what
  the CSS parser receives must be exactly what the body form writes, with no byte that ends a
  url-token or a string. A control shows the body form in an attribute lets `)` through. The
  template test now expects `css_url_attr` in an attribute and `css_url` in a `<style>` body.
- `test/native/h_escape_ctx_builtin.march`: ids 8 and 11, compiled against interpreted.
- `test/native/h_css_url_context.expected`: the query string of a URL in a `style` attribute is
  now written with `&amp;`.
- By hand in Chromium, compiled and interpreted output: with the fix the three elements are
  `position: static` and their background is the one URL; a URL with `?v=2&x=1` arrives intact.

## Not done here

- The proved specification of the CSS `url()` escaper (`stdlib/html.march`, a separate change)
  describes id 8. Id 11 has no specification yet; it is the same one with `&` out of the kept
  set, plus "no output byte starts a character reference other than `&amp;`".
- The JS and CSS value escapers were not audited again for the same class of bug. The JS string
  escaper writes `&` as `\u0026` and the strict CSS escape writes it as a hex escape, so neither
  keeps a raw `&`; the safe-shaped CSS values that are kept as they are do not admit `&`.
