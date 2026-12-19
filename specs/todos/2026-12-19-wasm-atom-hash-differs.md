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
