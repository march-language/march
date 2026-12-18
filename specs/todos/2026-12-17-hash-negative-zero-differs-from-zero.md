# `[P2]` `0.0 == -0.0` but their hashes differ (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Same on the interpreter, compiled and JS.

`HashMap.get` with `-0.0` misses an entry stored under `0.0`, `Enum.uniq([0.0, -0.0])` keeps both,
and a map can hold both as separate entries. Equal keys must hash equal.

Cause: the Float hash mixes the raw IEEE bits in all four copies: `hash` in
`lib/eval/eval_builtins.ml`, and `march_hash_float` in `runtime/march_runtime.c`,
`runtime/march_runtime_wasm.c` and `runtime/march_runtime.mjs`.

Seen alongside: JS prints `-0.0` as `0.` where the other two print `-0.`.
