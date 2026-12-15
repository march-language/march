`[P3]` `string_grapheme_count` counts codepoints natively and graphemes on JS (2026-12-14)

Split from `specs/progress/2026-12-14-shell-render-more-chars-count.md`, which fixed the one
stdlib caller that printed different text per backend (`ShellRender.string`/`raw`).

The builtin itself still disagrees: the interpreter (`string_grapheme_count` in
`lib/eval/eval_builtins.ml`) and the compiled runtime (`march_string_grapheme_count` in
`runtime/march_runtime.c`) count codepoints, while the JS runtime segments real grapheme
clusters. For `"é"` (e plus a combining acute) native gives 2 and JS gives 1; for a flag
pair or `"\r\n"` native gives 2 and JS gives 1.

Fix: make the native backends count extended grapheme clusters (UAX #29), or rename the native
behaviour and point callers at a real grapheme function. Check the other stdlib callers
(`grep -rn string_grapheme_count stdlib/`) for code that relies on the codepoint meaning.

## Fixed (2026-12-15)

Took the second option: the builtin's meaning is the codepoint count. `String.codepoint_count`
is built on it and documents codepoints, `String.grapheme_count` is documented as a legacy alias
that counts codepoints, and the only other stdlib callers (`ShellRender.string`/`raw`) were
already moved off it. So the JS runtime's `march_string_grapheme_count` now iterates the string
by codepoint instead of using `Intl.Segmenter`. The C and interpreter versions are unchanged.

New fixture `test/native/codepoint_count.march` (combining accent, CRLF, a flag pair, `héllo`,
empty) with native and `--target js` dune rules; the JS rule fails on the old runtime (`1 1 1`
for the first three lines). A real grapheme segmenter (UAX #29) would be a new function, not this
builtin.
