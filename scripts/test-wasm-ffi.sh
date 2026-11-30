#!/usr/bin/env bash
# Requires the March and Forge executables, Node, and wasm32 Clang with wasm-ld.
set -euo pipefail

cd "$(dirname "$0")/.."
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

mkdir -p "$scratch/bin" "$scratch/home" "$scratch/ffi sample/lib"
ln -s "${MARCH_BIN:-$PWD/_build/default/bin/main.exe}" "$scratch/bin/march"
ln -s "${FORGE_BIN:-$PWD/_build/default/forge/bin/main.exe}" "$scratch/bin/forge"
export PATH="$scratch/bin:$PATH" MARCH_HOME="$scratch/home"
export MARCH_RUNTIME_DIR="$PWD/runtime" MARCH_STDLIB="$PWD/stdlib"
cd "$scratch/ffi sample"

cat > forge.toml <<'TOML'
[package]
name = "ffi_sample"
version = "0.1.0"
type = "app"

[ffi]
sources = ["bridge.c"]
inputs = ["answer.h"]
TOML

cat > lib/ffi_sample.march <<'MARCH'
mod FfiSample do
  needs Ffi
  needs IO.Foreign

  extern "bridge" : Cap(Ffi) do
    fn scale(x : Int) : Int = "ffi_sample_scale"
    fn record(x : Int) : Unit = "ffi_sample_record"
  end

  fn main() : Unit needs IO.Foreign do
    record(scale(14))
  end
end
MARCH

cat > bridge.c <<'C'
#include "march_ffi.h"
#include "answer.h"

#ifdef __wasm__
static int64_t result;
void ffi_sample_record(int64_t x) { result = x; }

__attribute__((export_name("result")))
int64_t browser_result(void) { return result; }

#ifdef MARCH_WASM_TRACING_HEAP
#include "march_wasm_heap.h"
__attribute__((export_name("live_bytes")))
uint32_t live_bytes(void) {
    void *roots[] = {march_wasm_heap_alloc_atomic(16)};
    march_wasm_heap_collect(roots, 1);
    return march_wasm_heap_live_bytes();
}
#endif
#else
#include <inttypes.h>
#include <stdio.h>
void ffi_sample_record(int64_t x) { printf("%" PRId64 "\n", x); }
#endif

int64_t ffi_sample_scale(int64_t x) { return x * SCALE; }
C
printf '#define SCALE %s\n' 3 > answer.h

forge build --release
test "$(.march/build/release/ffi_sample)" = 42

# An independent browser package can use the same source and a target-specific
# manifest. Keep the native build above free of browser linker arguments.
cat > forge.toml <<'TOML'
[package]
name = "ffi_sample"
version = "0.1.0"
type = "app"

[ffi]
sources = ["bridge.c"]
inputs = ["answer.h"]
link = ["-Wl,--max-memory=1048576", "-DMARCH_WASM_HEAP_MAX_BYTES=1048576", "-DFREESTANDING_PROBE=1"]
TOML

cat >> bridge.c <<'C'
#ifdef __wasm__
#if !FREESTANDING_PROBE || __STDC_HOSTED__
#error Expected a freestanding compile with the declared FFI flags.
#endif
#endif
C

wasm=.march/build/release/ffi_sample.wasm
probe() {
    node - "$1" "$2" "$3" <<'JS'
const assert = require("node:assert/strict");
const fs = require("node:fs");
const [file, value, tracing] = process.argv.slice(2);
const module_ = new WebAssembly.Module(fs.readFileSync(file));
assert.deepEqual(WebAssembly.Module.imports(module_), []);
const { exports } = new WebAssembly.Instance(module_);
assert.ok(exports.memory instanceof WebAssembly.Memory);
assert.equal(typeof exports.march_island_init, "function");
assert.equal(typeof exports.march_alloc_export, "function");
assert.throws(() => exports.memory.grow(16), RangeError);
exports._start();
assert.equal(exports.result(), BigInt(value));
if (tracing === "true") {
  assert.equal(typeof exports.live_bytes, "function");
  assert.equal(exports.live_bytes(), 16);
} else {
  assert.equal(exports.live_bytes, undefined);
}
JS
}

forge build --target wasm32-unknown-unknown --release
probe "$wasm" 42 false
printf '#define SCALE %s\n' 4 > answer.h
forge build --target wasm32-unknown-unknown --release
probe "$wasm" 56 false
forge build --target wasm32-unknown-unknown --release --wasm-tracing-heap
probe "$wasm" 56 true
forge build --target browser --release --wasm-tracing-heap
probe "$wasm" 56 true
test "$(.march/build/release/ffi_sample)" = 42

# Switching back to the classic allocator may hit the previous cache entry.
forge build --target wasm32-unknown-unknown --release
probe "$wasm" 56 false

march --compile --target wasm32-unknown-unknown --wasm-tracing-heap --opt 2 \
    --ffi-c bridge.c --ffi-input answer.h --ffi-link -Wl,--max-memory=1048576 \
    --ffi-link -DMARCH_WASM_HEAP_MAX_BYTES=1048576 --ffi-link -DFREESTANDING_PROBE=1 lib/ffi_sample.march -o "direct output.wasm"
probe "direct output.wasm" 56 true
