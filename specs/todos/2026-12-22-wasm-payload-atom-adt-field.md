# `[P3]` WASM: a List, tuple, record or constructor inside a payload atom (2026-12-22)

Left from `specs/progress/2026-12-19-wasm-atom-hash-differs.md`.

Natively a payload atom's cell names a descriptor row for such a field
(`MARCH_ATOM_FIELD_DESC`, `runtime/march_extras.c`), which `show`, `hash` and `==` read. The
WASM runtime (`runtime/march_runtime_wasm.c`) has no descriptor table (`shape_meta` is off),
so on WASM:

- `to_string(:q([1, 2]))` is `q(#<tag:1>)`;
- `hash(:q([1, 2]))` is the hash of that text: not the native value, and the same as
  `hash(:q([3, 4]))`;
- `:q([1, 2]) == :q([1, 2])` is `false`: the field compares by identity.

Equal still implies the same hash. `march_float_to_string` there also prints at most six
decimals, so a Float payload with more hashes differently from native.

Fix: move the descriptor table, `ctor_render` and `eq_views` out of `march_extras.c` into a
file both runtimes compile (they need only the string and float formatters), and let
`Llvm_ctor_desc` run on WASM separately from the rest of `shape_meta`. Extend the atom
program in `scripts/test-wasm-runtime.sh`.
