`[P3]` `Gen` has no Unicode, byte, NaN/infinity or stateful generators.

From a downstream report ("Check/Gen has no stateful testing, Unicode, byte
or NaN/infinity generators"). stdlib/gen.march has `int`, `float`, `bool`,
`ascii_char`, `lowercase_char`, `string`, collections and combinators.

Small, independent pieces:
- `Gen.byte` (0..255) and `Gen.bytes` (a `Bytes` value), shrinking toward 0 /
  empty.
- `Gen.unicode_char` / `Gen.unicode_string`: any scalar value (excluding
  surrogates), weighted toward ASCII and multi-byte boundaries.
- `Gen.float_special`: a float generator that includes NaN, ±infinity, -0.0
  and subnormals.

Larger, needs a design: stateful (model-based) testing, i.e. generate a
command sequence against a model, run it against the system, shrink the
sequence on failure.
