# Freestanding WASM game runtime primitives

The freestanding runtime supplies the compiler's checked division, remainder,
and shift helpers. It traps on zero divisors and out-of-range shifts, and
preserves the distinct truncated, floor, and Euclidean integer operations.

Build the runtime with `MARCH_WASM_HOST_MATH` to route reached sine and cosine
calls to `math.sin` and `math.cos` host imports. Build it with
`MARCH_WASM_ARRAY_RC` to maintain the reference counts used by native-array
setters for copy-on-write. The count is independent of memory reclamation,
which the selected allocator controls. An embedder supplies its native-array
operations and any other host functions its module reaches.

`scripts/test-wasm-runtime.sh` uses Clang and Node to verify the default
ownership behavior, opt-in array counts, trigonometry imports, and checked
arithmetic.
