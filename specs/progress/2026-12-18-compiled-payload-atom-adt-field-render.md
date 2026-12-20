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

## Fixed (2026-12-20)

A payload atom whose fields include an ADT, record or tuple now carries a descriptor
for them. `emit_atom_cell` (`lib/tir/llvm_emit_alloc.ml`) builds a tuple-instance row
over the payload's types with `Llvm_ctor_desc.tuple_instance_id`, read with the
uniform-slot (erased) tokens, marks each such field `MARCH_ATOM_FIELD_DESC` (kind 4) in
the metadata word, and stores the row's table index (`march_ctor_table_ensure` base +
local id) in one extra slot after the payload. `atom_render` (`runtime/march_extras.c`)
reads a kind-4 field through that row's token, so it goes through `ctor_render` like a
constructor field does. A cell with no such field is laid out as before (no extra slot,
identical IR). The destructor and `march_atom_eq` stop at the payload count and never
read the extra slot.

Compiled output now matches the interpreter and JS: `q([1, 2])`, `t((1, 2))`,
`o(Some(1))`, `n(None)`, `s(Circle(3))`, `l(["a", "b"])`, `rec({ a: 1, b: "z" })`,
`nested(inner([1]))`. Because a compiled payload atom hashes its rendering,
`hash(:q([1, 2]))` now equals the interpreter's value (checked for List, tuple, Option,
user ADT, Float and mixed payloads) and `:q([1, 2])` no longer collides with
`:q([3, 4])`. The exception is gone from `specs/lang/interfaces.md` (Hash).

Tests: `test/native/atom_payload_adt_render.march` (one `.expected`, diffed interpreted,
compiled and under node by `test/dune`). `scripts/triage.sh --deep`: interpreted and
compiled match under every optional-pass switch. The sanitizer rung could not build here
(no `sanitizer/common_interface_defs.h`); `MARCH_TRACE_GC=1` reports the same live-at-exit
count before and after the change.

### Not changed

- WASM: `shape_meta` is off there (its runtime has no descriptor table), so a WASM cell
  keeps the old layout and rendering, and WASM atom hashes still differ for the reason in
  `specs/todos/2026-12-19-wasm-atom-hash-differs.md`. Not run here (no WASM toolchain).
- Compiled `==` on payload atoms still compares a List / ADT field by identity, so
  `:q([1, 2]) == :q([1, 2])` is `false` compiled. Filed as
  `specs/todos/2026-12-20-compiled-payload-atom-eq-adt-field.md`.
- The REPL JIT: `println(:q([1, 2]))` now prints the payload by name, but the atom's own
  name still prints as `<atom>` there, and the REPL's value printer (`pp_atom`,
  `lib/jit/repl_jit.ml`) still prints `t(#<tag:0>)` for a bare `:t((1, 2))`. Filed as
  `specs/todos/2026-12-20-jit-repl-payload-atom-render.md`.
- `--target js` prints a nullary atom inside a payload quoted (`m(":k")`): a JS nullary
  atom is a string at run time (documented at `march_atom_to_string`,
  `runtime/march_runtime.mjs`). The fixture leaves that case out.
