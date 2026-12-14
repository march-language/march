`[P3]` `String.split(s, "")` splits into bytes and breaks UTF-8 (2026-10-14)

Found when String's examples became checked doctests. The doc said an empty
separator "returns whole string" (`String.split("hello", "")` gives `["hello"]`);
every backend (native REPL, interpreter, compiled, browser REPL) actually returns one
string per **byte**:

    String.split("héllo", "")  ==  ["h", "\195", "\169", "l", "l", "o"]

so a multi-byte UTF-8 character is cut into invalid one-byte strings. The doc now
describes the real behaviour and points to `String.to_codepoints`
(stdlib/string.march, `split`).

Decide: keep byte splitting (documented hazard), split into codepoints or graphemes
(probably what a reader expects), or return `[s]` as the old doc claimed. Any change
is user-visible: CHANGELOG `### Changed`, and update the `split` doctest.

## Decision (2026-11-23, owner)

Split into code points: one string per UTF-8 code point, and an invalid byte is a piece of its
own. C and OCaml step by sequence length, JS uses `Array.from(s)`, and the WASM stub changes too.
First migrate `Msgpack.str_to_bytes` (`stdlib/msgpack.march`, about line 98) to `string_byte_at`:
it relies on today's byte split.

## Done (2026-12-14)

As decided: `String.split(s, "")` (the `string_split` builtin) returns one string per UTF-8
code point. A lead byte (C2-DF, E0-EF, F0-F4) followed by its continuation bytes is one piece;
any other byte (a stray continuation byte, C0/C1/F5-FF, a truncated sequence) is a one-byte
piece of its own, so joining the pieces always gives back `s`.

- C: `march_utf8_piece_len` + the empty-separator branch of `march_string_split`
  (runtime/march_runtime.c).
- Interpreter: `string_split` and `String.split` in lib/eval/eval_builtins.ml, same rule.
- JS: `march_string_split` uses `Array.from(s)` for an empty separator
  (runtime/march_runtime.mjs).
- March: `String.fold_split_ranges` / `fold_split` step by the same rule (`utf8_piece_len`),
  so they still give `split`'s fields exactly.
- First, as planned, `Msgpack.str_to_bytes` reads bytes with `string_byte_at`. Under the new
  split, the old code encoded "é" as one byte; the new `test_msgpack` case fails on it.
- `Yaml`'s string escaper also splits on `""`; it only compares ASCII pieces, so code points
  are fine there.

Not changed: the WASM runtime's `march_string_split` is a stub that returns `Nil` for every
separator, so it has no byte split to change. Also, this rule is stricter than
`String.to_codepoints`, which reads a stray continuation byte as a two-byte lead.

Tests: `test/stdlib/test_string.march` (code points, an invalid byte on its own, `fold_split`
and `fold_split_ranges` agreeing with `split`), `test/stdlib/test_msgpack.march` (a non-ASCII
string's bytes and round trip). A probe printed the same pieces interpreted, compiled and on
`--target js`.
