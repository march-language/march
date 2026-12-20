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

## Fixed (2026-12-20)

`derive Hash` on a record now combines its fields as the prelude's tuple, List, Option and
Result impls do: `acc * 31 + h` with `acc` and `h` first masked to 48 bits
(`$int_and(_, $int_shl(1, 48) + -1)`), so every intermediate stays below 2^53 and the JS
target's `int_wrapping_mul` never leaves its exact range. `$int_and` and `$int_shl` joined
`Ast.unshadowable_builtins`, so a program's own `fn int_and` cannot capture the derived body.
The mask is built from `int_shl`, not a literal, because the browser compiler's OCaml int is
32-bit.

This changes every derived record hash value with two or more fields, on every backend
(`{ a: "hello", b: "world" }` was `-1061670938544083128`, now `7652497979699016`). The
interpreter and compiled code still agree bit for bit; JS folds a hash above 2^53 as before,
so its value differs (`7652497979691935`). A derived variant hash (the constructor index) and
a one-field record (that field's hash) are unchanged.

Tests: test/native/hash_containers (a derived record as a `HashMap` key and hash
equalities, compiled, interpreted and `--target js`; JS threw the RangeError before) and
test/native/hash_containers_values (the raw value, compiled and interpreted).
