# `Html.escape` is proved, and its result is checked before it is returned

**Done:** 2026-12-31.

Before this change `Html.escape` had one law, a fixed example (`"a & b"` gives `"a &amp; b"`).
Nothing said what it does to every string. Now the refinement checker proves, for every input,
that the result holds no `<`, `>`, `"` or `'`, and that decoding it gives the input back.

## How the proof reaches a real string

The logic cannot reason about string contents (`specs/lang/refinement-types.md`, "What String
refinements do not do"). Two things close that gap.

**1. `string_byte_at` is readable in the logic.** It is an uninterpreted function of the string
and the index (`Reflect_state.byte_sym`). Each call in a query gets the three facts every
runtime guarantees: the result is in -1..255, it is 0 or more inside the string, and -1 outside.
So a function that walks a string by index is reflected, and a lemma can relate it to a list:

```march
@[decreases(len(s) - i)]
ghost pfn bytes_from(s : String, i : Int) : List(Int) do
  if i < 0 || i >= string_byte_length(s) do Nil
  else Cons(string_byte_at(s, i), bytes_from(s, i + 1)) end
end
```

**2. The result is checked, and the check is what is proved.** `escape` does not build its
result with proved code: a byte-by-byte builder in March was 20 times slower than the five
`replace_all` passes it would replace. It keeps those passes (`escape_by_replacing`) and gives
their answer to a checker, `escapes_at`, that walks both strings once and allocates nothing.

```march
fn escape(s : String) : String do
  if clean_from(false, s, 0) do
    clean_escapes(false, s, 0)                    -- lemma: a clean string is its own escape
    certified(false, s, s)
  else escape_checked(false, s, escape_by_replacing(s)) end
end

pfn escape_checked(attr : Bool, s : String, o : String) : String do
  if escapes_at(attr, s, 0, o, 0) do certified(attr, s, o)
  else string_from_chars(List.map(esc_back(attr, s, string_byte_length(s) - 1, Nil), fn b -> byte_to_char(b))) end
end

pfn certified(attr : Bool, s : String, o : {String | escapes_at(attr, s, 0, _, 0)}) : String do o end
```

`certified` is the identity with a precondition. The checker reports each call of it, so
`march --check --refine-report-sites=all` on any program lists two `proved` rows for
`html.march`: the two ordinary results of `escape` are the escape of its input.

## The laws (`stdlib/html.march`, "Proved escaping")

`esc_bytes(attr, xs)` is the specification: the escaper as a function on a list of bytes, never
run. `attr` is the attribute-value escaper, which also escapes the backtick.

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `escapes_sound` | a string the checker accepts holds exactly `esc_bytes` of the input's bytes | a checker that accepts `&gt;` for `<`, or a byte that does not match |
| `escapes_complete` | the checker accepts every correct output, so a right answer never goes to the fallback | a wrong width for `&quot;` |
| `esc_in_grammar` | escaped text is plain text and six character references, nothing else: every `&` starts one | a backtick left alone in an attribute value |
| `grammar_has_no_markup`, `esc_has_no_markup` | no `<`, `>`, `"` or `'` (no backtick in an attribute value): the text cannot open a tag or close a quoted attribute | an apostrophe left alone |
| `esc_round_trip` | decoding gives the input back, so nothing is lost and two inputs never collide | `<` and `>` escaped to the same text |
| `esc_concat` | the escape of a concatenation is the concatenation of the escapes | |
| `esc_length` | the result is at least as long as the input and at most six times as long | |
| `clean_escapes` | a string with nothing to escape is its own escape (the fast path) | a fast path that tests only for `&` |
| `esc_back_is_esc` | the fallback builds exactly `esc_bytes` | a fallback that reads the wrong byte |

Each slip in the last column is a mutation test in `test/test_refine_stdlib_list.ml`
(`html_escape_tests`), with two more for the certificate itself and seven for the URL laws
below. The same file holds the tests
of `string_byte_at` in the logic: seven laws that must prove and eight false statements that
must not.

The grammar is an automaton (`ref_step`): state 0 is plain text, the other seventeen are
positions inside `&amp;` `&lt;` `&gt;` `&quot;` `&#39;` `&#96;`. `ref_accepts` runs it and
`ref_decode` decodes with it.

## URL contexts

The same section specifies two more of the `~H` escapers, with nothing in the module running
them. `pct_bytes` is percent-encoding (`MARCH_ESC_URL_COMPONENT`): every byte but
`A-Z a-z 0-9 - . _ ~` becomes `%` and two upper-case hex digits. `path_bytes` is the path-segment
escaper (`MARCH_ESC_URL_PATH`): the same, except that a value of nothing but dots becomes `zSoyz`.

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `pct_escapes_sound` | a string the checker `pct_escapes_at` accepts holds exactly `pct_bytes` of the input | a checker that lets a reserved byte through |
| `pct_in_grammar`, `pct_grammar_bytes` | the output is unreserved bytes and `%HH`, so every byte of it is unreserved, `%` or a hex digit: no quote, `<`, `&`, `/`, `?`, `#`, space or control byte | lower-case hex digits |
| `pct_round_trip` | decoding gives the input back | the low hex digit written twice |
| `path_is_no_dot_segment` | the escape of a path segment is never `.`, `..` or another run of dots | a path escaper that keeps a run of dots |
| `path_accepts_sound`, `dots_from_is_all_dots` | what the path checker accepts is `zSoyz` for a run of dots and `pct_bytes` of the input otherwise | |

These laws need every input element to be a byte (`all_bytes`); `bytes_are_bytes` says the bytes
of a string are.

## The scheme allowlist

A hole that is a whole URL (`href="${url}"`, `MARCH_ESC_URL_WHOLE`) becomes `about:invalid#zSoyz`
unless its scheme is `http`, `https`, `mailto`, `tel` or `ftp`, or it has none. `scheme_ok` is
that test as a specification: it skips every byte up to a space and `DEL`, lower-cases, follows
a trie of the five names and gives up after 15 scheme bytes.

The law is about a second function written independently of the test. `browser_scheme(xs)` is
what a browser takes the scheme to be (the URL standard's scheme states after its clean-up
steps): leading spaces and control bytes dropped, tabs and newlines dropped anywhere, then a
letter followed by letters, digits, `+`, `-`, `.` up to a `:`.

| Lemma | Guarantee | A slip it catches |
|---|---|---|
| `allowed_url_has_allowed_scheme` | if `scheme_ok` lets a value through, a browser reads no scheme from it or one of the five | a test that does not skip a tab (`java\tscript:`), compares case-sensitively (`JavaScript:`), or allows a name outside the trie |
| `scheme_walk_is_model` | the test on a string (`scheme_ok_from`) is `scheme_ok` on its bytes | |
| `url_whole_accepts_sound` | what the whole-URL checker accepts is the replacement when the test refuses, and the attribute escape of the input otherwise | |

With `esc_round_trip` this is the whole chain for a URL attribute: the browser decodes the
attribute back to the input, and the input has no scheme outside the list.

`browser_scheme` is a model. It is 20 lines and follows the standard, but nothing checks it
against a browser.

## What is trusted

- The refinement checker and z3.
- `string_byte_at` and `string_byte_length` read the bytes the browser is sent.
- On the fallback path only, `byte_to_char` and `string_from_chars` write the bytes they are
  given. That path runs when `escape_by_replacing` returns something the checker refuses, which
  `escapes_complete` says a correct answer never is. `esc_back_is_esc` covers the list it builds;
  nothing covers the conversion to a string.

## The escapers of `~H`

A hole in a `~H` template does not call `Html.escape`. It calls the runtime's contextual escaper:
`runtime/march_ctx_escape.c` compiled, `lib/ctxesc/escape.ml` interpreted. No proof reaches
either. `test/native/h_escape_proved_spec.march` holds five of them to the specification by
test, through the `@[stdlib_internal]` `Html.escape_spec_accepts`, `Html.url_spec_accepts` and
`Html.url_whole_spec_accepts`:
ids 0 (element content), 1 (attribute value), 2 (URL component), 3 (whole URL) and 10 (URL path
segment), on every one-byte string, 4096 two-byte strings, 2000 pseudo-random ones, six runs of
dots and 24 URLs with and without a scheme, each in both runtimes, with no disagreement. The
other five contexts (CSS, JS) have no specification yet:
`specs/todos/2026-12-31-html-escape-proof-limits.md`.

## Cost

`march --compile --opt 2`, medians of three runs, the old `escape` against the new one:

| Input | Before | After |
|---|---|---|
| 54 bytes, nothing to escape | 0.23 µs | 0.19 µs |
| 54 bytes, 9 to escape | 0.32 µs | 0.77 µs |
| 6.8 kB, one byte in six to escape | 9 µs | 61 µs |
| 1.7 MB, the same mix | 3.6 ms | 18 ms |

A string with nothing to escape is now returned as it is, without the five passes. A string
with something to escape pays for the check: two byte reads per input byte, each a call into
the runtime. `~H` templates are not affected.

## Cost to the checker, and the change that keeps it small

These are the first stdlib functions that are both reflected and proved terminating by a
written `@[decreases]` metric, and the stdlib is checked with every program. Their eight
metric certificates are decided before the encoder (`early_metric_certs`), which costs every
`march --check` about 0.3 s of 10 s here.

That alone made one kind of program slower by a whole pass: a program with a lemma over a
recursive function that has no written metric (an index loop). The metric search found its
metric, and a search that succeeds in a pass with early certificates used to drop them and
start the module again (`Early_certs_abandoned`), so that the search cannot depend on the
route. `refine_check.ml` now restarts only when the search can reach an early-certified
function: when one of them is in the set a predicate or a proof of the program reaches (the
`needed` set the search already uses to pick its targets). Otherwise the scratch walk has the
same equations on both routes. Measured with the same compiler and only `html.march` swapped,
`--check` of such a program: 11.8 s before this PR, 13.6 s with the functions and the old
rule, 12.3 s with the new rule. A program that reasons about an `Html` function restarts, as
before.

`reflect-report` cases 24 and 26 run with `MARCH_REFINE_EARLY_CERTS=0`, where every written
metric is a late certificate: they now count the program's own re-checks, not the stdlib's
eight. Case 24 still requires no re-check at all for a trivial program on the default route.
Case 25 is new: the search keeps early certificates it cannot reach, drops those it can, and
the lemma proves on both.

`refine-early-certs` case 7 pinned the old rule (a successful search always costs one pass
more than the late route). It now checks both halves on one fixture: as many passes as the late
route when nothing reaches the early-certified function, one more when the lemma names it, and
in both the same diagnostics, certificates and unfolded functions as the late route.

Not covered by the argument: a refinement written on a type alias or a constructor field
belongs to no function in the reach graph. If a stdlib one named an early-certified function
and the searched cycle used that type, the two routes could search with different equations.
Both answers would be sound; they might differ. No such type exists today.

## Run-time changes

- `Html.escape` returns the same string as before for every input (the checker accepts exactly
  the old answer), on all three targets. `Html.escape_attr` is still `escape`.
- New: `Html.escape_spec_accepts`, `Html.url_spec_accepts` and `Html.url_whole_spec_accepts`
  (all `@[stdlib_internal]`), for the test above.
