# `[P3]` WASM: `hash` of an Atom differs from native and JS (2026-12-19)

`runtime/march_runtime_wasm.c`:

```c
int64_t march_hash_atom(void *a) { return march_hash_int((int64_t)(intptr_t)a); }
```

The comment says a nullary atom is "its interned FNV-1a value, mixed like an Int", as
native does. But the argument is a `void *` (`declare i64 @march_hash_atom(ptr %x)` in
`lib/tir/llvm_builtins.ml`), and on wasm32 `intptr_t` is 32 bits: the value hashed is the
pointer-width value, not the 64-bit atom (`Llvm_ctx.atom_hash`, 62 bits of FNV-1a). A
payload atom (a heap cell) is hashed by its address. Native
(`runtime/march_extras.c`, `march_hash_atom`) and JS (`runtime/march_runtime.mjs`) hash a
nullary atom as `march_hash_int` of the full value and a payload atom by FNV-1a of its
rendered text, so `hash(:ok)` and every container hash holding an atom differ on WASM, and
a payload atom's hash is not stable across runs.

Not run here (no WASM toolchain in this session); the mechanism above is from reading the
code, and the difference was reported during the stdlib fuzz PRs.

## Fix

Pass atoms to the WASM `march_hash_atom` as an `i64` (or rebuild the 64-bit value from the
`ptr` the way `emit_untag_shift ~wasm32` does), and port native's payload-atom branch
(render, then FNV-1a). Add a WASM case to whichever test pins atom hashes across backends.
Related: `specs/todos/2026-12-16-wasm32-option-int-31-bits.md`.

## Fixed (2026-12-22)

Run here after all: clang, `wasm-ld` and node were enough for `scripts/test-wasm-runtime.sh`.
Running it showed more than the hash was wrong:

- **Every primitive's hash differed.** `march_hash_int` was a different mixer (murmur3's
  constants) and no hash was masked to 62 bits. `march_runtime_wasm.c` now computes
  `march_runtime.c`'s values.
- **Nullary atoms did not work on wasm32 at all.** The word of a nullary atom is its 64-bit
  hash cut to a 32-bit pointer, but a `match` compared that word with the full hash, so it
  always took the default arm, and the name table looked it up by the full hash, so
  `to_string(:ok)` gave `:<atom>`. `Llvm_ctx.atom_word` is now the value to compare with.
  Two atoms of one program sharing a word are a compile error
  (`Llvm_toplevel.check_wasm32_atoms`): `==`, `match` and `show` could not tell them apart.
- **The hash cannot be rebuilt from the word**, so the first fix proposed above does not
  work: the upper half is gone by then. `march_hash_atom` recomputes it from the atom's name,
  which the program exports to the runtime as `march_wasm_atom_name` (the runtime has a weak
  default for a program that needs no names).
- **Payload atoms** now render, hash and compare as natively for Int, Bool, Unit, String,
  Float and Atom fields. The cell's metadata word records Unit and String fields (kinds 5
  and 6) on every target: this runtime's strings carry no tag of their own.

Still open, filed as `specs/todos/2026-12-22-wasm-payload-atom-adt-field.md`: a List, tuple,
record or constructor field of a payload atom.

Test: the atom program in `scripts/test-wasm-runtime.sh` runs natively and on wasm32 and
requires the same values. That script is not in CI. wasm64 and wasm32-wasi were not run
(no toolchain).
