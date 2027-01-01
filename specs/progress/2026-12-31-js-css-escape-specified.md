# The JS and CSS escapers of `~H` have proved specifications

**Done:** 2026-12-31. Builds on `specs/progress/2026-12-31-html-escape-proved.md`.

Five of the ten `~H` escapers had a proved specification in `stdlib/html.march`. The other
five now have one too: JS string (id 5), JS expression (id 9), CSS value (id 4), CSS
declaration list (id 7) and CSS `url(...)` (id 8). The ids are the ones in
`runtime/march_ctx_escape.h`.

As before, these are **specifications held to the running code by test**. No proof reaches
`runtime/march_ctx_escape.c` or `lib/ctxesc/escape.ml`. What is proved is about the
specification, and about the March checker the test uses to compare an escaper's answer with it.

Each context has the same four parts as the URL contexts:

1. a ghost specification on a list of bytes (`js_bytes`, `css_bytes`, `cu_bytes`);
2. a checker that walks two strings by index and allocates nothing for the escapes
   (`js_escapes_at`, `cssx_escapes_at`, `cu_escapes_at`), with a lemma that it accepts only the
   specification's output;
3. lemmas about the specification's output: which bytes it can hold, and what it decodes to;
4. a `@[stdlib_internal] fn ..._spec_accepts` that `test/native/h_escape_proved_spec.march`
   calls on the real escaper's answer.

78 new lemmas, none trusted or admitted. `march --check --stdlib-source stdlib/html.march`
proves 580 obligations (249 before) with no skip and no violation in the file.

## JS string (id 5) and JS expression (id 9)

`js_bytes` works on one byte at a time, with one exception:

| Input | Output |
|---|---|
| `\` | `\\` |
| line feed, carriage return, tab | `\n`, `\r`, `\t` |
| `<`, `>`, `=` | `\u003c`, `\u003e`, `\u003d` (lower-case hex) |
| any other byte below 32, `"`, `'`, `&` | `\u00HH` (upper-case hex) |
| the three bytes `E2 80 A8` (U+2028) or `E2 80 A9` (U+2029) | `\u2028`, `\u2029` |
| any other byte, including every byte above 126 | itself |

`js_expr_bytes` is `'`, then `js_bytes` of the input, then `'`.

The grammar of the output is an automaton with eleven states (`js_step`). Eight are positions in
an escape. Three are plain text: after nothing special, after a raw `E2`, and after a raw
`E2 80`, where `A8` or `A9` is refused. So "no raw line separator" is part of the grammar.

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `js_escapes_sound`, `js_string_accepts_sound` | a string the checker accepts holds exactly `js_bytes` of the input | a checker that accepts `\u2028` for U+2029 |
| `js_expr_accepts_sound` | for an expression hole: exactly `'`, `js_bytes` of the input, `'` | a checker that does not ask for the closing `'`, or accepts `"` in front |
| `js_in_grammar` | the output is plain bytes and the escapes above, nothing else: every backslash starts an escape | |
| `js_grammar_has_no_unsafe_byte`, `js_grammar_has_no_line_separator`, `js_has_no_unsafe_byte` | no raw `"`, `'`, line feed, carriage return or other control byte, `<`, `>`, `&`, `=`, and no raw U+2028 or U+2029 | an apostrophe left raw; U+2029 left raw |
| `js_round_trip` | reading the output as a JS parser reads a string literal gives the input bytes back | `\r` and `\n` escaped to the same text |

Together: an escaped value cannot end the string literal (no raw quote, no raw line terminator,
no lone backslash), cannot end the `<script>` element (no `<`), and cannot end a quoted `on*`
attribute (no quote, no `&` to start a character reference). For an expression hole the two
apostrophes the escaper adds are the only ones in the output, so the value is one string literal.

The induction for the grammar carries three facts at once (`js_inv`): the escape of `xs` is
accepted from the plain state, from "after `E2`" unless `xs` starts with `80 A8`/`80 A9`, and
from "after `E2 80`" unless `xs` starts with `A8`/`A9`. A raw `E2` in front of the escape of
the rest is safe only because of the second fact.

## CSS value (id 4) and CSS declaration list (id 7)

One escaper with a flag. A byte is **plain** when it is a letter, a digit, `-`, `_`, `#`, `%`,
`.`, `,` or a space, and in a declaration list also `:` or `;`.

`css_bytes(decl, xs)` is `xs` itself when `xs` has the **safe shape**, and otherwise the strict
escape `cssx_bytes`: each byte that is not plain becomes `\`, two upper-case hex digits and a
space.

The safe shape (`css_shape`) is: every byte is plain or a parenthesis; every `(` comes straight
after an identifier that, lower-cased, is one of 33 function names (`css_fn_listed`, one line
per name: `var`, `calc`, `rgb`, ...); every `)` closes an open `(`; none is left open. The
specification carries the identifier being read as a list and compares it with the names. An
earlier draft used a trie of 170 states, as the scheme test does; the lemma that the trie reads
the names needed one solver query per state and took minutes, so the list is used instead and
there is no trie to trust.

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `cssx_escapes_sound` | a string the strict checker accepts holds exactly `cssx_bytes` of the input | a checker for a value that keeps `:` and `;` |
| `cssx_in_grammar`, `cssx_grammar_bytes` | strictly escaped text is plain bytes and `\HH ` and nothing else; every byte is plain or a backslash | an escape with no closing space |
| `cssx_round_trip`, `css_round_trip` | decoding gives the input bytes back, whether the value was kept or escaped | |
| `css_shape_bytes` | every byte of a value of the safe shape is plain or a parenthesis | |
| `css_shape_walk_is_model` | the shape test on a string is the specification's test on its bytes | a walk that lets a `)` with no `(` through, compares names case-sensitively, or refuses `:` in a declaration list |
| `css_bytes_are_safe` | the output has the safe shape or is strictly escaped text; every byte is plain, `\`, `(` or `)` | a value returned as it is whatever its shape |
| `css_accepts_sound` | what the checker accepts is exactly `css_bytes` of the input | a declaration list escaped as a value |

So the output never holds `"`, `'`, `<`, `>`, `&`, `/`, `*`, `{`, `}`, `@`, `!`, `=`, a control
byte or a byte above 126, and outside a declaration list never `:` or `;`. A backslash only
starts a closed escape. A parenthesis appears only in a value of the safe shape.

Two limits of what this says:

- **The list of names is a definition, not a theorem.** `css_fn_listed` is the allowlist. No
  law says it has the right names in it. The test holds it to the C and OCaml lists: each of the
  33 names in nine forms (as a call, in upper case, with a byte added in front or behind, with
  its last byte missing, unclosed, nested).
- **The round trip is on bytes.** A browser reads `\C3 \A9 ` as the two characters U+00C3 and
  U+00A9, not as `é`, and reads `\00 ` as U+FFFD. The escaper escapes each byte of a UTF-8
  sequence on its own. That is safe, and it garbles non-ASCII text in a value that is not of the
  safe shape. Fixed since, those bytes are kept: `specs/progress/2026-12-31-css-escape-garbles-non-ascii.md`.

## CSS `url(...)` (id 8)

`scheme_ok` (already specified for whole URLs), then `cu_bytes`: a byte is kept when it is
unreserved or one of `/ : ? # @ [ ] ! $ & * + , ; = %`, and any other byte becomes `%` and two
upper-case hex digits. A value the scheme test refuses becomes `about:invalid#zSoyz`.

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `cu_escapes_sound`, `css_url_accepts_sound` | what the checker accepts is the replacement when the scheme test refuses, and `cu_bytes` of the input otherwise | a checker that skips the scheme test |
| `cu_bytes_are_safe` | every output byte is one the escaper keeps: no `(`, `)`, `"`, `'`, `<`, `>`, `\`, backtick, space, control byte or byte above 126 | a `)` kept |
| `cu_same_url` | a URL parser reads the same bytes from the output as from the input (`url_decode`: `%HH` is a byte, any other `%` stays) | the low hex digit written twice |
| `cu_has_allowed_scheme` | if the scheme test lets a value through, a browser reads no scheme from the output, or one of the five allowed | |

This encoding is not one-to-one, on purpose: `%` is kept so that a URL that is already encoded
stays as it is, and so `(` and `%28` both give `%28`. `cu_same_url` is the law that holds
instead of a round trip.

### A bug this found in the escaper: `&` is kept

`cu_bytes_are_safe` cannot say "no byte that is special in an HTML attribute", because the
escaper keeps `&`. In a `style` attribute the browser decodes character references before the
CSS parser runs. So the value

```
x&#41;;position:fixed;top:0
```

in `<div style="background:url(${u})">` is written as it is, and Chromium reads the attribute as
`background:url(x);position:fixed;top:0)`: the element has `position: fixed`. The value closed
the `url(` and wrote a declaration. `javascript&#58;alert(1)` passes the scheme test the same
way (the `&` ends the scheme-shaped prefix) and reaches the CSS parser as `javascript:alert%281%29`.
Both escapers (C and OCaml) do this, so the test shows no disagreement. In a `<style>` element
there are no character references and the laws above are the whole story.

The specification describes the escaper as it is, and the proved laws are only the ones that
hold. The fix is a change to the escaper, which was out of scope here. It landed with this work:
a `style` attribute has its own escaper now (`specs/progress/2027-01-01-css-url-escaper-attribute-ampersand.md`).

## The test

`test/native/h_escape_proved_spec.march` now runs all ten escapers on every input, in both
runtimes (the `.expected` file is the interpreter's output; the dune rule diffs the compiled
binary against it). Inputs: the empty string and every one-byte string; 6,656 two-byte strings
(26 first bytes, among them `\`, `(`, `)`, `%`, `E2`, `80`, `A8`, `A9`); 2,000 pseudo-random
strings from the first generator and 2,000 from a second that draws mostly JS and CSS bytes
(pieces of a line separator, backslashes, quotes, parentheses, the letters of `var`); 37 JS
cases (line separators whole, cut short, overlapping, split by an escaped byte; `</script>`;
text that already looks escaped); 72 CSS cases; the 33 function names in nine forms each; 24
CSS URLs. Every count of disagreements is 0. It also prints the verdict of each new
specification on 29 answers, right and wrong: a raw apostrophe, `\u2029` for U+2028,
upper-case `\u003C`, an unclosed `var(` kept and an escape with no closing space are refused.

`test/test_refine_stdlib_list.ml` (`js_css_escape_tests`) has 16 planted bugs, each of which
must break a named law: 4 for the JS string, 2 for the JS expression, 7 for the two CSS value
escapers (2 of them only for a value or only for a declaration list), 3 for the CSS URL.

## Cost to the checker

Four new functions are reflected and have a written `@[decreases]` metric (`js_escapes_at`,
`cu_escapes_at`, `cssx_escapes_at`, `css_shape_from`); `js_bytes` recurses structurally, on the
list after a line separator, and needs none. `march --check` of a one-function program, private
`HOME`, fresh directory, nine runs each, alternating, user CPU time: median 6.37 s before
(6.17 to 6.83), 6.54 s after (6.43 to 6.65). That is +0.17 s, under 3%. It is under the 5% at
which ghost walkers and a test-only checker would have been the better trade, so the checkers
stay runtime functions and the test calls the same code the lemmas are about. The cost includes
parsing and typechecking 1,300 more lines of `html.march`, which ghost walkers would not remove.

**One shape cost a whole pass, and the suite caught it.** `js_escapes_at` steps three bytes
after a line separator. With the test for one written only as `ls_at(s, i)`, the step stays
inside the string because the third byte was read, and that is a fact about `string_byte_at`:
it reaches a lemma, not the termination check that runs before the encoder
(`early_metric_certs`). So the metric was certified late, and a late certificate re-runs the
whole check, for every program. `reflect-report` cases 24 and 25 failed on it. The walk now
tests `i + 2 < string_byte_length(s)` in an `if` of its own, as the C escaper does, and all
twelve metrics of `html.march` are decided early. The same bound inside one condition
(`i + 2 < len && ...`) is not enough: the termination check does not split a conjunction.

The suite pays more than a user does: a mutation test of `html.march` checks every lemma of the
module again, 134 now and 56 before, about 25 s a test here.

## What is trusted

- The refinement checker and z3.
- `string_byte_at` and `string_byte_length` read the bytes of the string.
- The decoders (`js_decode`, `css_decode`, `url_decode`) are models, written from the
  ECMAScript, CSS and URL rules for the escapes these escapers write. Nothing checks them
  against a browser.
