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

## Fixed (2026-12-22)

The descriptor table, the renderer, `march_hash_atom` and `march_atom_eq` moved out of
`runtime/march_extras.c` into `runtime/march_ctor_desc.h`, which each runtime includes once
after defining what differs: allocation, locking, the String and tagged-Int accessors, the atom
name lookup and the fallback for a value no descriptor names. The WASM runtime's own copies are
gone. `Llvm_emit_alloc.atom_cell_desc` no longer skips WASM.

Three things needed care on wasm32:

- a pointer slot is the low half of its 8 bytes, and the other half is not written, so a slot is
  read by its token (`cd_load_slot`);
- a tagged Int past 31 bits is a box (`CD_SLOT_INT`);
- the tracing heap does not scan static data, so the table is allocated in blocks it is told to
  keep (`cd_perm_alloc`), as it is for cached string literals.

Still different on WASM: a Float payload prints, and so hashes, with at most six decimals
(`march_float_to_string` there). A String in a slot of unknown type prints as `#<tag:0>`: that
runtime's strings carry no tag. Descriptors are emitted for payload atoms only, so `to_string`
of a user ADT without a `Show` still has no WASM runtime entry point.

Test: the atom program in `scripts/test-wasm-runtime.sh` (not in CI) now covers lists, tuples,
options, records and user constructors, with Ints past 31 bits, natively and on wasm32.
`scripts/test-wasm-allocator.sh` passes; `test-wasm-ffi.sh` needs `forge`, which is not built
here. wasm64 was only compiled, not run.
