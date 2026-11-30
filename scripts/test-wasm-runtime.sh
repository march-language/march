#!/usr/bin/env bash
# Requires Node and a wasm32-capable Clang. Set MARCH_WASM_CLANG to choose Clang.
set -euo pipefail

cd "$(dirname "$0")/.."
clang=${MARCH_WASM_CLANG:-clang}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT

build() {
    local output=$1
    shift
    "$clang" --target=wasm32-unknown-unknown -ffreestanding -nostdlib -O2 \
        -Wl,--no-entry -Wl,--export-memory -Wl,--fatal-warnings \
        runtime/march_runtime_wasm.c "$@" -o "$scratch/$output.wasm"
}

rc_exports=(
    -Wl,--export=march_alloc
    -Wl,--export=march_incrc,--export=march_incrc_local
    -Wl,--export=march_decrc,--export=march_decrc_local
    -Wl,--export=march_decrc_freed
)
build default "${rc_exports[@]}"
build array-rc -DMARCH_WASM_ARRAY_RC "${rc_exports[@]}"
build math -DMARCH_WASM_HOST_MATH -Wl,--export=march_math_sin,--export=march_math_cos
checked_exports=()
for op in div_op mod_op idiv imod ediv emod ifloordiv ifloormod fdiv shl shr; do
    checked_exports+=("-Wl,--export=march_checked_$op")
done
build checked "${checked_exports[@]}"

node - "$scratch" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const root = process.argv[2];
function moduleFor(name) {
  return new WebAssembly.Module(fs.readFileSync(`${root}/${name}.wasm`));
}
function instanceFor(name) {
  return new WebAssembly.Instance(moduleFor(name)).exports;
}

function cell(runtime, tag, refs) {
  const addr = runtime.march_alloc(32n);
  const view = new DataView(runtime.memory.buffer);
  view.setBigInt64(addr, refs, true);
  view.setInt32(addr + 8, tag, true);
  return { addr, count: () => view.getBigInt64(addr, true) };
}

const plain = instanceFor('default');
const plainArray = cell(plain, -6, 1n);
plain.march_incrc(plainArray.addr);
assert.equal(plain.march_decrc_freed(plainArray.addr), 0n);
assert.equal(plainArray.count(), 1n);

const rc = instanceFor('array-rc');
const array = cell(rc, -6, 1n);
rc.march_incrc(array.addr);
rc.march_incrc_local(array.addr);
assert.equal(array.count(), 3n, 'retained array is shared and must copy on write');
rc.march_decrc(array.addr);
rc.march_decrc_local(array.addr);
assert.equal(array.count(), 1n, 'sole remaining array owner can write in place');
assert.equal(rc.march_decrc_freed(array.addr), 1n);
assert.equal(array.count(), 0n);

const other = cell(rc, 1, 1n);
const immortal = cell(rc, -6, 1n << 40n);
for (const addr of [other.addr, immortal.addr, 0, 3, rc.memory.buffer.byteLength - 8]) {
  rc.march_incrc(addr);
  assert.equal(rc.march_decrc_freed(addr), 0n);
}
assert.equal(other.count(), 1n);
assert.equal(immortal.count(), 1n << 40n);

const math = moduleFor('math');
const imports = WebAssembly.Module.imports(math).map(({ module, name }) => `${module}.${name}`);
assert.deepEqual(imports.sort(), ['math.cos', 'math.sin']);
const trig = new WebAssembly.Instance(math, { math: { sin: Math.sin, cos: Math.cos } }).exports;
assert.equal(trig.march_math_sin(0.25), Math.sin(0.25));
assert.equal(trig.march_math_cos(0.25), Math.cos(0.25));

const checked = instanceFor('checked');
const minI64 = -(1n << 63n);
for (const [op, a, b, result] of [
  ['div_op', -7n, 3n, -2n], ['mod_op', -7n, 3n, -1n],
  ['idiv', 7n, -3n, -2n], ['imod', minI64, -1n, 0n],
  ['ediv', -7n, -3n, 3n], ['emod', -7n, -3n, 2n],
  ['emod', -1n, minI64, -minI64 - 1n],
  ['ifloordiv', 7n, -3n, -3n], ['ifloormod', 7n, -3n, -2n],
  ['fdiv', 2, 0.25, 8],
  ['shl', 1n, 62n, 1n << 62n], ['shr', -4n, 1n, -2n],
]) {
  assert.equal(checked[`march_checked_${op}`](a, b), result, op);
}
for (const op of ['div_op', 'mod_op', 'idiv', 'imod', 'ediv', 'emod', 'ifloordiv', 'ifloormod']) {
  assert.throws(() => checked[`march_checked_${op}`](1n, 0n), WebAssembly.RuntimeError);
}
assert.throws(() => checked.march_checked_div_op(minI64, -1n), WebAssembly.RuntimeError);
for (const zero of [0, -0]) {
  assert.throws(() => checked.march_checked_fdiv(1, zero), WebAssembly.RuntimeError);
}
for (const count of [-1n, 63n]) {
  assert.throws(() => checked.march_checked_shl(1n, count), WebAssembly.RuntimeError);
  assert.throws(() => checked.march_checked_shr(1n, count), WebAssembly.RuntimeError);
}
console.log('wasm32 array ownership, host trigonometry, and checked arithmetic passed');
JS
