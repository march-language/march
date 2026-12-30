# WebAssembly Target

## Status: Tier 1 Complete (code changes done; awaiting wasi-sdk + wasmtime for end-to-end test)

## Overview

March's LLVM IR codegen (`lib/tir/llvm_emit.ml`) produces textual LLVM IR and shells out to `clang` for native compilation. This architecture makes WASM a natural second target — LLVM already knows how to emit WASM, so the codegen layer needs minimal changes. The real effort is in porting the C runtime.

## What changes in the compiler

### llvm_emit.ml

- Parameterize target triple (currently hardcoded `arm64-apple-macosx15.0.0`) to emit `wasm32-wasi` or `wasm64-wasi`.
- Pointer size: current object layout assumes 8-byte pointers. WASM32 uses 4-byte pointers, so either parameterize `ptr_size` throughout emission or target wasm64 (less ecosystem support but fewer changes).
- Add `--target wasm32-wasi --sysroot=<wasi-sdk>` to the clang invocation path.

### CLI

- New flag: `--target wasm` (or `--target wasm32-wasi` / `--target wasm64-wasi`).
- Output `.wasm` instead of native binary.

## Runtime porting

The C runtime (`runtime/march_runtime.c` ~2,000 lines, `runtime/march_http.c` ~1,500 lines) is heavily POSIX. Each subsystem has different WASM readiness:

| Subsystem | Files | WASM impact | Effort |
|-----------|-------|-------------|--------|
| Allocation (calloc/free) | march_runtime.c | Works via wasi-libc linear memory | Low |
| Atomic RC (`_Atomic int64_t`) | march_runtime.c | Degrades to plain ops in single-threaded WASM; correct | Low |
| Math (sin, cos, sqrt, …) | march_runtime.c | Works via wasi-libc | Low |
| Strings | march_runtime.c | Pure memory ops; works | Low |
| Ord/Hash (splitmix64, FNV-1a) | march_runtime.c | Pure compute; works | Low |
| File I/O (open, read, write, stat) | march_runtime.c | Partially supported via WASI `fd_*` calls | Medium |
| pthreads (actors, scheduler) | march_runtime.c | No threads in core WASM; WASI-threads experimental | High |
| Networking (TCP, HTTP, WebSocket) | march_http.c | No sockets in WASM; WASI networking is phase-2 proposal | High |
| Capabilities & supervision | march_runtime.c | Depends on actor system | High |
| dlopen/dlsym (JIT/REPL) | jit_stubs.c | Not applicable; JIT doesn't make sense in WASM | N/A |

### What the browser runtime covers

`runtime/march_runtime_wasm.c` has everything that needs no operating system: strings,
numbers, JSON, hashing, `~H` holes, records, native arrays, the logger and capabilities.
Most of it is the native runtime's own source. Code both runtimes need lives in a header
(`march_values.h`, `march_digest.h`, `march_records.h` and so on) that each includes after
defining the `MR_` macros of `march_portable.h`; `march_wasm_libc.h` supplies the few C
library functions that code calls. `march_wasm_crypto.c` (Ed25519, X25519, ML-KEM, ML-DSA)
is compiled only for a program that calls one of them.

`runtime/wasm-missing.list` names what a browser module cannot have: files, sockets,
processes, threads, the actor scheduler, the Vault, catching a panic. A program that
reaches one is refused with a diagnostic (`bin/wasm_report.ml`) that names the March
function and the reason. `test/test_builtin_compiled_lowering.ml` keeps the list exact.

### What the page must supply

A module imports a function only if the program uses it, and the driver prints a note
with the names when there are any. A module without them instantiates with `{}`.

| Import module | Functions | Used by |
|---|---|---|
| `"march"` | `now_ms() -> f64` | `System.now`, `System.now_ms`, `System.monotonic_time`, `UUID.v7`, a `Logger` with an appender |
| `"march"` | `random_bytes(ptr: i32, len: i32)` | `Crypto.random_bytes`, `Random.int`, `UUID.v4` and other random functions |
| `"math"` | `sin`, `cos`, `exp`, `pow`, ... | the `Math` functions of the same names |

```js
let wasm;
const imports = {
  march: {
    now_ms: () => Date.now(),
    random_bytes: (ptr, len) =>
      crypto.getRandomValues(new Uint8Array(wasm.memory.buffer, ptr, len)),
  },
  math: Math,
};
wasm = (await WebAssembly.instantiateStreaming(fetch("island.wasm"), imports)).instance.exports;
```

`println` does nothing in a browser module, and a panic is a WebAssembly trap. Both
`march_print` and `march_println` are weak: a C file given with `--ffi-c` can define them.

The driver links a browser module with `--stack-first` and a 256 KiB stack, so a stack
overflow traps instead of overwriting static data. Pass both if you link one yourself:
`-Wl,--stack-first -Wl,-z,stack-size=262144`.

### Custom allocators in freestanding wasm32

The freestanding browser runtime uses a bump allocator by default. To link
your own allocator, compile `runtime/march_runtime_wasm.c` with
`-DMARCH_WASM_EXTERNAL_ALLOC` and supply `void *march_alloc(int64_t size)`
in the same module. Return a non-null, eight-byte-aligned pointer to at least
`size` zeroed bytes in that module's linear memory, or trap on failure. Store
1 in the first eight bytes to give the object its one reference, as the
built-in allocators do; an object left at zero is never counted, so it is
never reused or written in place.

This option changes where allocations come from. The runtime counts every
object's references as the native runtime does, so compiled code reuses a
cell and a native array set writes in place only for a sole owner, but it
never frees anything. An embedder that reclaims storage must track live
allocations, including pointers retained by cached string literals.

### Host-driven tracing heap in freestanding wasm32

To use March's bounded, non-moving heap, compile `runtime/march_runtime_wasm.c`
with `-DMARCH_WASM_TRACING_HEAP` and link `runtime/march_wasm_heap.c` into the
same freestanding module. Include `runtime/march_wasm_heap.h` in the embedder
bridge. For example, with a bridge exporting one or more entry points:

```sh
clang --target=wasm32-unknown-unknown -ffreestanding -nostdlib -O2 \
  -DMARCH_WASM_TRACING_HEAP -Iruntime -Wl,--no-entry -Wl,--export-memory \
  program.ll bridge.c runtime/march_runtime_wasm.c runtime/march_wasm_heap.c \
  -o program.wasm
```

At a safepoint after March returns, call
`march_wasm_heap_collect(roots, count)`. Supply every allocation start kept
across that boundary in embedder state, JS handles, or unmanaged storage.
There must be no suspended March frames. The collector scans the aligned
32-bit words in each reachable allocation for more allocation starts. A
pointer into the middle of an allocation does not keep it alive. Keep the
owner rooted if the host retains an interior pointer. Other word values that
happen to equal an allocation start can keep the allocation alive.
Runtime-managed cached string literals are kept automatically.

Collection reuses and coalesces free space without moving live allocations.
The heap owns linear-memory growth after its first allocation. It traps if
an allocation needs more than the cap, which defaults to 256 MiB of total
linear memory and can be set with `-DMARCH_WASM_HEAP_MAX_BYTES=<bytes>` when
compiling `runtime/march_wasm_heap.c`. Set a positive multiple of 64 KiB
below 4 GiB, with room for the module's stack, static data, and heap.
The allocation-start bitmap reserves one byte per 64 bytes of the cap.
A stricter linker or engine limit still applies. WebAssembly pages remain
reserved for reuse after collection. `march_wasm_heap_live_bytes()` reports
aligned payload bytes retained by the last collection.

## Implementation tiers

### Tier 1 — Pure compute ✅ (code complete; end-to-end pending toolchain install)

Get pure functional March programs compiling to WASM. No actors, no networking, no file I/O.

**Implemented:**
- `lib/tir/llvm_emit.ml`: `target_config` type (`Native | Wasm64Wasi | Wasm32Wasi | Wasm32Unknown`).
  `emit_preamble` and `emit_module` accept `~target`; triple is dynamic.
  `@march_tls_reductions` emitted as plain global (not `thread_local`) for WASM targets.
- `bin/main.ml`: `--target wasm64-wasi | wasm32-wasi | wasm32-unknown-unknown | native`.
  Detects wasi-sdk via `WASI_SDK_PATH` or `/opt/wasi-sdk`; outputs `.wasm`; skips HTTP/scheduler C files; passes `-DMARCH_WASM`.
- `runtime/march_runtime.c`: `#ifndef MARCH_WASM` guards around `pthread.h`, `march_scheduler.h`, and the entire actor/capability section.
  `#else` section provides no-op / panic stubs for all actor API functions.
- `test/wasm_tier1.march`: smoke test covering arithmetic, fib, closures, variants, Option, strings, RC list traversal.
- `runtime/build_wasm.sh`: standalone script to build runtime .o and compile+run a `.march` file via wasi-sdk.

**Verified:** `--emit-llvm --target wasm64-wasi` emits correct triple; `@march_tls_reductions` is plain global; all 50 native tests still pass.

**Pending:** Install wasi-sdk + wasmtime to run the end-to-end test:
```sh
brew install wasi-sdk wasmtime
./runtime/build_wasm.sh test/wasm_tier1.march
# or:
march --compile --target wasm64-wasi test/wasm_tier1.march
wasmtime --wasm memory64 wasm_tier1.wasm
```

What works in Tier 1: arithmetic, strings, closures, pattern matching, variants, records, Perceus RC, TCO, all pure stdlib.

### Tier 2 — WASI CLI programs (~2–3 weeks)

Add file I/O, stdin/stdout, command-line args via WASI preview 2.

- Implement WASI-compatible file operations in runtime.
- Map `march_print` / `march_println` to WASI fd_write on stdout.
- CSV module works (file-based).
- March programs can be useful CLI tools running in Wasmtime.

### Tier 3 — Actors in WASM (~4–6 weeks)

Actor concurrency is the hard problem. Options:

1. **Cooperative single-threaded scheduler** — rewrite actor `march_spawn` to use coroutine-style cooperative multitasking on one thread. No real parallelism but preserves the programming model. Closest to what Erlang's BEAM does (M:N scheduling) but with M=1.
2. **WASI-threads** — experimental extension; not widely supported yet. Would allow closer parity with native but ties March to bleeding-edge runtimes.
3. **Web Workers (browser only)** — each actor maps to a Worker with `postMessage` for send/receive. Browser-specific; doesn't help server-side WASM.

Recommendation: option 1 (cooperative scheduler) is the most portable and aligns with March's actor semantics. Real parallelism can come later when WASI-threads stabilizes.

### Tier 4 — Browser target / JS interop (additional ~2–3 weeks on top of Tier 1–3)

**Goal:** Compile March FE code to WASM for use in browsers with JS interop.

The `wasm32-unknown-unknown` target is already wired in (`--target wasm32-unknown-unknown`).
Remaining work:

- Emit JS glue code for imports/exports (a `march_glue.js` sidecar generated alongside `.wasm`).
- `extern` declarations for JS imports: `extern fn alert(msg : String) : Unit = "alert"`.
- DOM interop via extern declarations (or a `dom.march` stdlib module).
- Asset pipeline (`.wasm` + `.js` loader, `<script type="module">` integration).
- `wasm-bindgen`-style marshalling for complex types (strings, closures across the boundary).
- Note: `wasm32-unknown-unknown` has no OS; file I/O and networking must come from JS imports.

## Dependencies

- **wasi-sdk** — provides clang cross-compilation toolchain and wasi-libc.
- **wasmtime** or **wasmer** — for running/testing WASI binaries.
- No changes needed to the March language, parser, typechecker, TIR, or optimization passes.

## Key risk: pointer size

The object layout in `llvm_emit.ml` uses a 16-byte heap header (8B RC + 4B tag + 4B pad) and 8B-per-field slots. On wasm32, pointers are 4 bytes. Two options:

1. **Target wasm64** — keeps all sizes identical, but wasm64 has limited runtime support (Wasmtime supports it; browsers do not yet).
2. **Parameterize layout** — add a `target_ptr_size` to the codegen context and compute offsets dynamically. More work upfront, but future-proofs for any target.

## Recommendation

Start with **Tier 1** targeting **wasm64-wasi** to minimize codegen changes. This gets pure March programs running in Wasmtime with ~1 week of effort and validates the pipeline end-to-end. Port to wasm32 later when browser support matters.
