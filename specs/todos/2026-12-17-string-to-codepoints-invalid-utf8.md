# `[P2]` `String.to_codepoints` returns negative or merged values on invalid UTF-8 (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

Bytes `[195, 97]` give `[-31]`; `[240, 97, 98, 99]` give `[-29]`; `[240, 159, 152]` give
`[240, -2088]`. The doc says invalid sequences come back "as individual byte values" and
results lie in 0x0 to 0x10FFFF.

Cause: `decode_go` (`stdlib/string.march:675-705`) never checks that the following bytes are
continuation bytes, and treats 0x80 to 0xC1 as lead bytes. The builtin `string_to_codepoints`
has the same flaw and also differs between backends: `[240, 159, 152]` is `[240, -2088]`
interpreted and `[240, 274877904856]` compiled (`unsigned b` in `runtime/march_runtime.c`).
