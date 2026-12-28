# Browser islands: library code, and a clear error for the rest

After `~H` holes and `Json.parse` linked (`2026-12-27-wasm-islands-h-holes-and-json-parse.md`),
487 runtime functions still did not exist for `wasm32-unknown-unknown`. Many need no
operating system: `Json.to_string`, the comparison behind a `Map` with String keys,
`Base64`, hashes. Reaching one gave `wasm-ld: undefined symbol: march_...`.

## Fixed (2026-12-27)

**The browser runtime includes the native code.** Sections of `march_runtime.c` and
`march_extras.c` moved into headers that both runtimes include:

| Header | Code |
|---|---|
| `march_values.h` | equality, ordering, hashing, `int_pow`, SIMD boxes and their text |
| `march_text.h` | `Char`, code points, searching |
| `march_json_text.h` | number and string writers, the JSON encoder |
| `march_arrays.h` | typed and native arrays, sorts, `RingBuf` |
| `march_records.h` | record shapes, `record_*` |
| `march_digest.h` | SHA, MD5, HMAC, PBKDF2, Base64, Bytes |
| `march_random.h` | random bytes, UUIDs |
| `march_logger.h` | `Logger` |

`march_portable.h` has the macros for what differs (an `Int` in a list slot is a box
outside 31 bits on wasm32), and `march_wasm_libc.h` the C library functions they call.
gcc gives the same `-O2` code for the native functions as before, except that the logger
reads the clock through one more function.

**Record introspection** needs field names in the module. The compiler emits them for
wasm32 only when a program calls `record_*` or reads a field through an erased type
(`Llvm_emit_data.needs_record_shapes`). Such a read used to return a wrong Int.

**The clock, random bytes and `Math`** are imports the page supplies, only when used.
The driver names them (`specs/wasm_target.md`, "What the page must supply").

**What a browser cannot do is a March error** (`wasm_unsupported`, `bin/wasm_report.ml`).
The linker still decides, because it has dropped what nothing reaches. The driver maps
its undefined symbols to builtins, finds the shortest call path from an entry point in
the unoptimized TIR, and points at the call in the user's source. A symbol that is not
the runtime's (an `extern` with no C file) still shows the linker's text.

Bugs found on the way:

- An island whose `type Msg` had a constructor without arguments did not compile
  (`march_string_eq` was declared twice), and the exported `march_island_msg_from_name`
  numbered constructors after skipping those with arguments.
- The IR called some runtime functions without declaring them (actor replies, inlined
  native array code), which clang refused before the linker ran.
- `march_string_lit` keeps the pointer it is given on wasm, but the shared code passes
  stack buffers to it. An `Int` in a `~H` hole of erased type could print other bytes.
- `record_from_list` with Float values stored a box's address as the Float's bits, natively
  too (`test/native/record_from_list_float.march`).
- Ordering Strings compared signed bytes, so `"é" < "a"`.

306 functions stay in `runtime/wasm-missing.list`. They need files,
sockets, processes, threads, the actor scheduler, the Vault, or a caught panic
(`try_call`), or are gzip, zstd and brotli.

Simd's fused multiply-add has no WebAssembly instruction: `march_wasm_simd_math.h` has
`fma` and `fmaf` (musl's algorithm), equal to glibc's on 60 million random cases.

## Tests

- `scripts/test-wasm-islands.sh`: `test/wasm/{values,records,crypto,host}.march` and more
  of the native golden programs give the same bytes on wasm32 as natively;
  `test/wasm/reject/` pins the error texts; `test/wasm/msg.march` the `Msg` export.
- `check-runtime-sources.sh` (Check 7) fails when either runtime stops including a header.
- `test_builtin_compiled_lowering` checks the prototypes of both wasm C files.
- Once, by hand: every `test/native` program that needs no operating system ran on wasm32
  and matched its `.expected` file, except the JS-only ones and two that look at the shape
  of an `IOList`.
