# Browser wasm32 builds with C bindings

Run `forge build --target wasm32-unknown-unknown --release` to compile a browser
application and link its C bridge from `forge.toml`:

```toml
[ffi]
sources = ["native/bridge.c"]
inputs = ["native/bridge.h"]
link = ["-Wl,--max-memory=268435456"]
```

The corresponding compiler options are repeatable `--ffi-c`, `--ffi-input`,
and `--ffi-link`. Each browser `link` element is one Clang argument. Forge
resolves relative source, input, `-I`, `-L`, and bare link file paths against
the declaring project. The cache hashes sources, explicit inputs such as headers,
and bare link files. It also includes the linker arguments and the allocator mode.

Browser builds use freestanding Clang with the March runtime headers on the
shim include path and export linear memory. A C function can publish a host
entry point with `__attribute__((export_name("name")))` or a linker argument
such as `-Wl,--export=name`. March's `_start` and island entry points are
explicit exports so unrelated stdlib methods can be discarded by the linker.
Set `MARCH_WASM_CLANG` to select a wasm32-capable Clang with `wasm-ld`.

Both commands accept `--wasm-tracing-heap` for the browser target. The option
links `march_wasm_heap.c` and exposes its header to the C shims. The host calls
`march_wasm_heap_collect` at a safepoint with every retained allocation start.
See `runtime/march_wasm_heap.h` for the root contract. The default remains
the bump allocator.

`scripts/test-wasm-ffi.sh` builds a real Forge package and runs its native
counterpart and the two browser allocator modes under Node. It also exercises
the direct compiler path, a project path containing spaces, a declared linear
memory limit, and cache invalidation after editing a C header.
