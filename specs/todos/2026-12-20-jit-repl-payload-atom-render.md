# `[P3]` REPL JIT prints a payload atom's name as `<atom>` and its ADT fields as tags (2026-12-20)

Found while fixing the compiled payload-atom rendering
(specs/progress/2026-12-18-compiled-payload-atom-adt-field-render.md).

```
march> println(:x(1))
<atom>(1)
march> :t((1, 2))
= t(#<tag:0>)
```

The interpreter prints `x(1)` and `t((1, 2))`.

- `println` in a JIT fragment renders through `atom_render` (runtime/march_extras.c), which
  names the atom from the registered per-module name tables
  (`march_atom_name_registered`). A JIT fragment's atoms are not registered there, so the
  name prints as `<atom>`. The payload renders correctly since the 2026-12-20 fix.
- The REPL's value printer (`pp_atom`, `lib/jit/repl_jit.ml`) reads the payload slots
  itself and has no access to the runtime's descriptor table, so a field of kind
  `MARCH_ATOM_FIELD_DESC` (4) falls to its generic word classifier. It could call the
  runtime's `march_atom_value_to_string` instead of re-deriving the rendering.
