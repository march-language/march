# `[P2]` `derive Hash` on a record throws RangeError under `--target js` (2026-12-18)

Found while fixing specs/progress/2026-12-17-hash-missing-for-containers.md.

```march
mod Main do
  needs IO.Console
  type P = { a : String, b : String }
  derive Hash for P
  fn main() needs IO.Console do
    println(int_to_string(hash({ a: "hello", b: "world" })))
  end
end
```

Interpreted and compiled print `-1061670938544083128`. `--target js` throws
`RangeError: int_wrapping_mul: result 146983305305966870 overflows the exact integer range`.

Cause: a derived record hash combines its fields with `$int_wrapping_add(
$int_wrapping_mul(acc, 31), hash(field))` (lib/desugar/desugar_derive.ml). A JS hash is folded
into [0, 2^53), so `acc * 31` leaves the exact range at once, and `march_int_wrapping_mul`
(runtime/march_runtime.mjs) throws once a wrapped result is outside +-(2^53 - 1) instead of
wrapping. Any program that hashes such a record on the JS target, including a `HashMap` or
`Map` key, fails.

The container impls added in stdlib/prelude.march on 2026-12-18 avoid this by masking both sides
to 48 bits before combining, so the sum stays below 2^53. `derive Hash` could do the same, but
that changes every derived hash value on every backend; or the JS target could wrap
`int_wrapping_*` and fold instead of throwing. Done when the repro prints a value on JS.
