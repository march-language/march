`[P2]` char_* builtins: the interpreter stops on input that is not exactly one byte, native code reads the first byte (2026-11-11)

The char builtins (`char_is_alpha`, `char_is_digit`, `char_is_alphanumeric`, `char_is_whitespace`,
`char_is_uppercase`, `char_is_lowercase`, `char_to_uppercase`, `char_to_lowercase`, `char_to_int`)
match `[VString c] when String.length c = 1` in the interpreter and otherwise stop with
"expected single-char string". Compiled code and the native REPL take the first byte of whatever
string they get (0 for the empty string). A multi-byte character such as "é", a two-character
string, or "" therefore stops one backend and gives a silent answer on the other.

Repro:

```march
mod A do
needs IO.Console
fn main(_c : Cap(IO.Console)) do
  println(to_string(char_to_int("é")))
end
end
```

Expected: the same result on every backend (either a stop everywhere or one documented value).
Actual (interpreted / compiled): `run-time error: char_to_int: expected single-char string`, exit 1 / `195`, exit 0.
Also: `char_is_digit("12")` stops / `true`; `char_to_uppercase("ab")` stops / `A`;
`char_to_int("")` stops / `0`; `char_is_alpha("é")` stops / `false`.

Source: the `char_*` entries in lib/eval/eval_builtins.ml (about lines 1687-1722) against the
`march_char_*` functions in runtime/march_runtime.c. Found by the 2026-10-18 doc sweep; re-verified 2026-11-11 on a7110f95f.

## Decision (2026-11-23, owner)

First-byte semantics on every engine, as the C runtime documents: each `char_*` builtin reads
the first byte of its argument. The interpreter stops refusing input that is not exactly one
byte; the JS runtime stops using `codePointAt` and Unicode classes; the whitespace set is the same
everywhere. To settle in the fix and document in the builtin reference: the answer for `""`, and
whether `\f` and `\v` count as whitespace (C says yes, the interpreter no).

Order: fix 2026-11-11-bytes-from-list-out-of-range.md first, because natively `byte_to_char` is
`march_char_from_int`.

## Fixed (2026-12-12)

First-byte semantics everywhere, with the C runtime as the reference:

- Interpreter (`lib/eval/eval_builtins.ml`): each `char_*` reader takes any string and
  looks at byte 0. Empty: predicates false, `char_to_int` 0, the case maps `""`.
  Whitespace gained `\f` and `\v`, the C set (settled: yes).
- JS (`runtime/march_runtime.mjs`): a `__march_first_byte` helper (the raw byte of a
  byte-string unit, else the UTF-8 lead byte of the first code point) backs every reader;
  `char_is_alpha`, `char_is_uppercase`, `char_is_lowercase`, `char_to_uppercase` and
  `char_to_lowercase` were missing on the target and are now mapped in
  `lib/tir/js_emit.ml`. The case maps return a one-byte string (`march_byte_to_char`).
- JS `char_from_int` was `String.fromCodePoint(n)`; it is now the byte `n & 0xFF`, as the
  interpreter and `march_char_from_int` already were (the stdlib's Msgpack and Http use it
  as a byte constructor).

Documented in `stdlib/char.march`'s header and `Char.is_whitespace`, and in the
march-lang skill's builtin table.

Test: `test_char_builtins_first_byte` (`test/test_codegen.ml`) prints a table over
`"a"`, `"Z"`, `"5"`, `" "`, `"é"`, `"12"`, `"ab"`, `"Ab"`, `""`, `"\t"`, `"_"`, `\f`, `\v`
and byte 200, plus `char_from_int(233)`, on the interpreter, compiled and under node, and
requires all three to print the same table. Before: the interpreter stopped at `"é"` and
the JS build failed (five builtins had no JS implementation).
