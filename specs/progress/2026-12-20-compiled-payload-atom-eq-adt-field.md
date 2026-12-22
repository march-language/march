# `[P3]` Compiled `==` on payload atoms is false for equal List / ADT fields (2026-12-20)

Found while fixing the payload-atom rendering
(specs/progress/2026-12-18-compiled-payload-atom-adt-field-render.md).

```march
mod E do
  needs IO.Console
  fn main() do
    println(to_string(:q([1, 2]) == :q([1, 2])))   -- compiled: false
  end
end
```

The interpreter and `--target js` print `true`. `march_atom_eq` (runtime/march_runtime.c)
compares each payload slot with `march_poly_eq`, which cannot compare two distinct List
(or other ADT, tuple, record) cells structurally, so two equal atoms built separately
compare unequal. A field kind of `MARCH_ATOM_FIELD_DESC` now names the field's descriptor
row, so an equality walk could use it the way `atom_render` does; it needs a structural
compare per descriptor token (Float `0.0 == -0.0`, NaN), which rendering equality would get
wrong.

## Fixed (2026-12-22)

`march_atom_eq` moved to `runtime/march_extras.c`, beside `atom_render`, and reads each
payload field through its own cell's descriptor, as rendering does. A field becomes an
`eq_view` (what the slot holds: an Int, a Float, a String, a node with a constructor row,
...) and two views are compared by structure: floats by value (`0.0 == -0.0`, NaN is not
itself), strings by content, constructors by name, records by field names. Two cells may
describe the same field differently (`:n(None)` with and without a known element type), so
the views, not the tokens, are compared. The last field is a loop, so a long list does not
grow the stack. A tagged immediate in an erased slot takes the other side's reading.

Equal atoms must hash equal, and the hash is the rendering's, which showed three gaps:

- `:x(0.0)` and `:x(-0.0)` are equal but render differently. `march_hash_atom` and the
  interpreter's `hash_value` skip the `-` of a float zero (JS renders both as `0`).
- `None` of a type variable (`:o(None)`, `:o([None])`) rendered as `nil`. The table did not
  describe an Option of unknown argument at all; `Llvm_ctor_desc.nullary_niche_id` now
  writes a row set with only the null constructor, and any other word stays generic.
- A Unit payload rendered as `0`; its field is now described.

The descriptor array is no longer freed when it grows: renders and `==` read it without
the mutex.

Not covered: fields past the 14th of one atom have no recorded kind (they never had), so
such a List field still compares by identity and prints by tag.

Tests: `test/native/atom_payload_adt_eq.march` (one `.expected`, diffed interpreted,
compiled and under node; also run by hand with `--jit`), two lines added to
`test/native/atom_payload_adt_render.march`. ASAN could not run here (no clang sanitizer
runtime). WASM compares atoms by their word; see
`specs/progress/2026-12-19-wasm-atom-hash-differs.md`.
