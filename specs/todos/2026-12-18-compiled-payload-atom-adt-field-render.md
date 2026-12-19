# `[P3]` A compiled payload atom prints a list, tuple or constructor field wrongly (2026-12-18)

Found while fixing the payload-atom hash (specs/progress/2026-12-17-hash-missing-for-containers.md).

```march
mod E2 do
  needs IO.Console
  fn main() do
    println(:q([1, 2]))
    println(:t((1, 2)))
    println(:o(Some(1)))
  end
end
```

| Backend | Output |
|---|---|
| interpreter | `q([1, 2])` / `t((1, 2))` / `o(Some(1))` |
| `--target js` | same as the interpreter |
| compiled | `q(#<tag:1>)` / `t(#<tag:0>)` / `o(1)` |

`atom_render` (runtime/march_extras.c) renders a payload field whose kind the atom cell
does not record (anything but Int, Bool, Atom) through the generic path. That path cannot
name an ADT or tuple, so it prints a tag.

Because `hash` of a payload atom is the string hash of its rendering (`march_hash_atom`),
these atoms also hash differently compiled than interpreted. The compiled hash is still
consistent (equal atoms hash equal), but `:q([1, 2])` and `:q([3, 4])` collide.
specs/lang/interfaces.md (Hash) names this as the one exception to interpreter/compiled
hash agreement.

Fix: record a type descriptor for ADT and tuple payload fields in the atom cell's
metadata (or stamp the cell), and render through `ctor_render`. Then drop the exception
from interfaces.md.
