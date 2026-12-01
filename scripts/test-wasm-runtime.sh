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
    -Wl,--export=march_decrc_freed,--export=march_decrc_last
)
build default "${rc_exports[@]}"
build array-rc -DMARCH_WASM_ARRAY_RC "${rc_exports[@]}"
build math -DMARCH_WASM_HOST_MATH -Wl,--export=march_math_sin,--export=march_math_cos
checked_exports=()
for op in div_op mod_op idiv imod ediv emod ifloordiv ifloormod fdiv shl shr; do
    checked_exports+=("-Wl,--export=march_checked_$op")
done
build checked "${checked_exports[@]}"

# Numeric support a pure-March library reaches: Float boxes, native float and
# int arrays (copy-on-write without counts, in place for a sole owner with
# them), 128-bit multiply for checked Int arithmetic, host logarithms, and
# user panics. The probe builds Lists the way compiled code lays them out.
cat > "$scratch/numeric_probe.c" <<'C'
#include <stdint.h>
void *march_alloc(int64_t sz);
void *march_alloc_float(double v);
void *native_float_arr_from_list(void *lst);
void *native_float_arr_to_list(void *arr);
double march_unbox_float(void *p);
void *native_int_arr_from_list(void *lst);
int64_t native_int_arr_get(void *arr, int64_t i);
static void *nil(void) { void *c = march_alloc(24); *(int32_t *)((char *)c + 8) = 0; return c; }
static void *cons(void *head, void *tail) {
    void *c = march_alloc(32);
    *(int32_t *)((char *)c + 8) = 1;
    *(void **)((char *)c + 16) = head;
    *(void **)((char *)c + 24) = tail;
    return c;
}
__attribute__((export_name("probe_float_list"))) double probe_float_list(void) {
    void *lst = cons(march_alloc_float(1.5), cons(march_alloc_float(-2.25), nil()));
    void *back = native_float_arr_to_list(native_float_arr_from_list(lst));
    double sum = 0.0;
    int n = 0;
    while (*(int32_t *)((char *)back + 8) == 1) {
        sum += march_unbox_float(*(void **)((char *)back + 16)) * (n == 0 ? 1.0 : 10.0);
        back = *(void **)((char *)back + 24);
        n++;
    }
    return n == 2 ? sum : -1.0;
}
__attribute__((export_name("probe_int_list"))) int64_t probe_int_list(void) {
    void *lst = cons((void *)(intptr_t)((3 << 1) | 1), cons((void *)(intptr_t)((-4 * 2) | 1), nil()));
    void *arr = native_int_arr_from_list(lst);
    return native_int_arr_get(arr, 0) * 100 + native_int_arr_get(arr, 1);
}
__attribute__((export_name("probe_mul_hi"))) int64_t probe_mul_hi(int64_t a, int64_t b) {
    return (int64_t)(((__int128)a * (__int128)b) >> 64);
}
__attribute__((export_name("probe_mul_lo"))) int64_t probe_mul_lo(int64_t a, int64_t b) {
    return (int64_t)((__int128)a * (__int128)b);
}
C
numeric_exports=(
    -Wl,--export=march_alloc_float,--export=march_unbox_float
    -Wl,--export=native_float_arr_make,--export=native_float_arr_get
    -Wl,--export=native_float_arr_set,--export=native_float_arr_length
    -Wl,--export=march_panic_user,--export=march_math_log,--export=march_incrc
)
build numeric -DMARCH_WASM_HOST_MATH "$scratch/numeric_probe.c" "${numeric_exports[@]}"
build numeric-rc -DMARCH_WASM_HOST_MATH -DMARCH_WASM_ARRAY_RC "$scratch/numeric_probe.c" "${numeric_exports[@]}"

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

// Every heap object is counted, as natively: a record or constructor cell as
// well as an array, with or without the old array-only flag.
for (const name of ['default', 'array-rc']) {
  const rc = instanceFor(name);
  for (const tag of [-6, 0, 3]) {
    const object = cell(rc, tag, 1n);
    rc.march_incrc(object.addr);
    rc.march_incrc_local(object.addr);
    assert.equal(object.count(), 3n, `${name}: a retained object is shared and must not be reused in place`);
    rc.march_decrc(object.addr);
    rc.march_decrc_local(object.addr);
    assert.equal(object.count(), 1n, `${name}: the sole remaining owner can write in place`);
    assert.equal(rc.march_decrc_freed(object.addr), 1n);
    assert.equal(object.count(), 0n);
  }
  // A last-reference drop releases a record's fields only when it held the last one.
  const record = cell(rc, 0, 2n);
  assert.equal(rc.march_decrc_last(record.addr), 0n);
  assert.equal(record.count(), 1n);
  assert.equal(rc.march_decrc_last(record.addr), 1n);
  // march_alloc gives a new object its one reference.
  const fresh = rc.march_alloc(32n);
  assert.equal(new DataView(rc.memory.buffer).getBigInt64(fresh, true), 1n);
  // Uncounted (zero), immortal, null, misaligned and out-of-bounds values are left alone.
  const uncounted = cell(rc, 0, 0n);
  const immortal = cell(rc, -6, 1n << 40n);
  for (const addr of [uncounted.addr, immortal.addr, 0, 3, rc.memory.buffer.byteLength - 8]) {
    rc.march_incrc(addr);
    assert.equal(rc.march_decrc_freed(addr), 0n);
    assert.equal(rc.march_decrc_last(addr), 0n);
  }
  assert.equal(uncounted.count(), 0n);
  assert.equal(immortal.count(), 1n << 40n);
}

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
const hostMath = { math: { log: Math.log } };
for (const variant of ['numeric', 'numeric-rc']) {
  const numeric = new WebAssembly.Instance(moduleFor(variant), hostMath).exports;
  assert.equal(numeric.march_unbox_float(numeric.march_alloc_float(-0.125)), -0.125, variant);
  const arr = numeric.native_float_arr_make(3n, 1.5);
  assert.equal(numeric.native_float_arr_length(arr), 3n);
  assert.equal(numeric.native_float_arr_get(arr, 2n), 1.5);
  const next = numeric.native_float_arr_set(arr, 1n, 7.25);
  assert.equal(numeric.native_float_arr_get(next, 1n), 7.25);
  // Counts are kept with or without the old flag: a sole owner is updated in
  // place, and a shared array is copied, leaving the other holder's untouched.
  assert.equal(next, arr, `${variant}: a sole owner is updated in place`);
  numeric.march_incrc(arr);
  const copied = numeric.native_float_arr_set(arr, 0n, 9.5);
  assert.notEqual(copied, arr, `${variant}: a shared array is copied`);
  assert.equal(numeric.native_float_arr_get(arr, 0n), 1.5, `${variant}: the other holder's array is untouched`);
  assert.throws(() => numeric.native_float_arr_get(arr, 3n), WebAssembly.RuntimeError);
  assert.equal(numeric.probe_float_list(), 1.5 + 10 * -2.25);
  assert.equal(numeric.probe_int_list(), 3n * 100n - 4n);
  for (const [a, b] of [[3n, 5n], [-7n, 9n], [(1n << 62n) + 12345n, -(1n << 40n) - 3n], [-1n, -1n]]) {
    const p = BigInt.asIntN(128, a * b);
    assert.equal(numeric.probe_mul_lo(a, b), BigInt.asIntN(64, p));
    assert.equal(numeric.probe_mul_hi(a, b), BigInt.asIntN(64, p >> 64n));
  }
  assert.equal(numeric.march_math_log(2.5), Math.log(2.5));
  assert.throws(() => numeric.march_panic_user(0), WebAssembly.RuntimeError);
}
console.log('wasm32 array ownership, host trigonometry, checked arithmetic and numeric support passed');
JS
