# Browser wasm32 runtime: string helpers are stubs

`runtime/march_runtime_wasm.c` defines several string builtins as stubs:
`march_string_split` returns an empty list, `march_string_split_first` returns
its input, `march_string_to_float` returns None, `march_string_last_index_of`
returns None, and trim, replace, replace_all, case conversion, repeat, reverse
and padding return the input unchanged.

A program compiled for the browser that parses text silently computes wrong
results. Concretely: Vigil's snapshot restore (`VigilFloat.decode` splits
`"<hi>:<lo>:<e>"`) would fail in the browser, which the NYC subway live map
needs (it restores detector snapshots at page load).

**Done when:** each listed helper matches `march_runtime.c` on the browser
target, with cases in `scripts/test-wasm-runtime.sh`, and a compiled program
that splits and parses strings gives the same output native and wasm32.

## Fixed (2026-12-16)

`runtime/march_runtime_wasm.c` now implements every helper named above, each giving what
the function of the same name in `march_runtime.c` gives for the same bytes: `split`
(an empty separator splits into UTF-8 code points), `split_first`, `replace`,
`replace_all`, `to_lowercase` / `to_uppercase` (ASCII only), `trim` / `trim_start` /
`trim_end`, `repeat`, `reverse`, `pad_left` / `pad_right`, `last_index_of` and `to_float`.

Three more were wrong in the same way and are fixed with them:

- `march_string_index_of` and `march_string_to_int` returned a heap cell with a tag
  (and, for None, a non-null empty cell). Compiled code reads `Option(Int)` in the niche
  form on every target: null is None, `(n << 1) | 1` is Some(n). So `String.index_of` gave
  Some(half an address) for a miss, and `to_int` never failed. Both now return the niche
  form. `to_int` also accepted `12abc` (as 12) and the empty string (as 0); it now reads
  what `strtoll` reads with the whole string consumed, like the native one.
- `march_string_grapheme_count` returned the byte length; it now counts code points.

`string_to_float` has no `strtod` to call. The accepted grammar is a copy of
`march_float_syntax_ok`. The value is computed exactly: the digits (up to 800, the rest
only break ties) become one big integer, the decimal exponent is applied by a
multiplication or by floor divisions that remember whether anything was cut off, and the
top 53 bits (fewer for a subnormal) are rounded once, to nearest, ties to even. Hex floats
go through the same last step.

A result never points into its argument: each is a fresh allocation, which the tracing
heap needs. No scratch memory is used (a list is built front to back).

### Limit that remains: 31-bit `Some(Int)` on wasm32

The niche word is a pointer, 32 bits on wasm32, so `Some(n)` holds 31 bits
(`lib/tir` emits `trunc i64 to i32; ashr 1` when it reads one). `string_to_int` returns
None for a value outside `[-2^30, 2^30)` instead of a wrong number, and an index past
2^30 cannot be returned. This is the compiler's representation of `Option(Int)` on
wasm32, not a runtime matter: a `Some(big)` built by compiled code is cut the same way,
silently (reproduced).
Vigil's `"<hi>:<lo>:<e>"` restore works only while each part fits 31 bits. Filed as
`specs/todos/2026-12-16-wasm32-option-int-31-bits.md`.

### Tests

`scripts/test-wasm-runtime.sh` (not run by CI; needs node and a wasm32 clang):

- a `strings` build with cases for every function above, expected values checked against
  a native run of the same calls. These fail on the old runtime (first failure:
  `split "12:34:-5" by ":"`).
- `to_float` against the JS runtime's `march_string_to_float` (the reference that
  `test/native/string_to_float_grammar.march` pins to the native runtime): about 100
  hand-picked strings (ties, subnormals, the overflow edge, 900-digit inputs, hex floats,
  everything the grammar rejects) and 4,000 generated decimals; the bits must be equal.
- with a built compiler: one March program that splits, trims, parses and rebuilds
  strings, compiled natively and for `wasm32-unknown-unknown`, folding each result into
  one number through a C function. Both give the same number.

`scripts/test-wasm-allocator.sh` and `scripts/test-wasm-ffi.sh` still pass.
