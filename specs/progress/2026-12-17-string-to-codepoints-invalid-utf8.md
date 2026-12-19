# `[P2]` `String.to_codepoints` returns negative or merged values on invalid UTF-8 (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

Bytes `[195, 97]` give `[-31]`; `[240, 97, 98, 99]` give `[-29]`; `[240, 159, 152]` give
`[240, -2088]`. The doc says invalid sequences come back "as individual byte values" and
results lie in 0x0 to 0x10FFFF.

Cause: `decode_go` (`stdlib/string.march:675-705`) never checks that the following bytes are
continuation bytes, and treats 0x80 to 0xC1 as lead bytes. The builtin `string_to_codepoints`
has the same flaw and also differs between backends: `[240, 159, 152]` is `[240, -2088]`
interpreted and `[240, 274877904856]` compiled (`unsigned b` in `runtime/march_runtime.c`).

## Resolution (2026-12-19)

All three decoders follow RFC 3629: `decode_go`/`decode_at` in
`stdlib/string.march` (`String.to_codepoints`), the interpreter's
`string_to_codepoints` (`lib/eval/eval_builtins.ml`) and
`march_string_to_codepoints` (`runtime/march_runtime.c`). A lead byte must be
C2-DF, E0-EF or F0-F4 and be followed by enough 10xxxxxx bytes; a decoded value
that is overlong (below 0x80, 0x800 or 0x10000 for its width), a surrogate
(D800-DFFF) or above 0x10FFFF is invalid. A byte that does not start a valid
sequence gives its own value and advances one byte, so `[195, 97]` is
`[195, 97]`, `[240, 159, 152]` is `[240, 159, 152]`, `[192, 128]` is
`[192, 128]` and `[237, 160, 128]` is `[237, 160, 128]`. The native decoder no
longer reads `unsigned` arithmetic into an `int64_t`, so it agrees with the
interpreter on every input. The JS target decodes JS (UTF-16) strings with
`[...s]` and is unchanged.

Pinned by `test/native/string_builtin_bytes.march` (compiled and interpreted,
both `String.to_codepoints` and the builtin) and the codepoint rows of
`test/native/string_builtin_parity.march` (all three backends).
