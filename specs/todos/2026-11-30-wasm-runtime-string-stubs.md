# Browser wasm32 runtime: string helpers are stubs

`runtime/march_runtime_wasm.c` defines several string builtins as stubs:
`march_string_split` returns an empty list, `march_string_split_first` returns
its input, `march_string_to_float` returns None, `march_string_last_index_of`
returns None, and trim, replace, replace_all, case conversion, repeat, reverse
and padding return the input unchanged.

A program compiled for the browser that parses text silently computes wrong
results. Concretely: Vigil's snapshot restore (`VigilFloat.decode` splits
`"<hi>:<lo>:<e>"`) would fail in the browser, which the NYC subway live map
needs (it restores detector snapshots at page load).

**Done when:** each listed helper matches `march_runtime.c` on the browser
target, with cases in `scripts/test-wasm-runtime.sh`, and a compiled program
that splits and parses strings gives the same output native and wasm32.
