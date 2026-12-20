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
