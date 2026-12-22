#!/usr/bin/env bash
# Requires Node and a wasm32-capable Clang. Set MARCH_WASM_CLANG to choose Clang.
# With a built compiler (MARCH_BIN, default _build/default/bin/main.exe) it also
# compiles one string-parsing March program natively and for wasm32 and requires
# the same result from both; without one that part is skipped, and says so.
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

# String builtins that build strings, lists and options. They were stubs
# (specs/progress/2026-12-16-wasm-runtime-string-builtins.md).
string_exports=(-Wl,--export=march_alloc,--export=march_unbox_float)
for fn in split split_first replace replace_all to_lowercase to_uppercase trim trim_start \
          trim_end repeat reverse pad_left pad_right grapheme_count index_of last_index_of \
          to_int to_float; do
    string_exports+=("-Wl,--export=march_string_$fn")
done
build strings "${string_exports[@]}"

node - "$scratch" "$PWD/runtime/march_runtime.mjs" <<'JS'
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

// ── String builtins ────────────────────────────────────────────────────────
// Expected values are what march_runtime.c gives for the same bytes.
const S = instanceFor('strings');
const enc = new TextEncoder();
function bytesOf(v) { return typeof v === 'string' ? enc.encode(v) : Uint8Array.from(v); }
// A march_string: header, length (i64) at 16, data pointer at 24.
function str(v) {
  const bytes = bytesOf(v);
  const data = S.march_alloc(BigInt(bytes.length + 1));
  const head = S.march_alloc(32n);
  new Uint8Array(S.memory.buffer).set(bytes, data);
  new Uint8Array(S.memory.buffer)[data + bytes.length] = 0;
  const view = new DataView(S.memory.buffer);
  view.setBigInt64(head + 16, BigInt(bytes.length), true);
  view.setUint32(head + 24, data, true);
  return head;
}
function bytesAt(ptr) {
  const view = new DataView(S.memory.buffer);
  const len = Number(view.getBigInt64(ptr + 16, true));
  const data = view.getUint32(ptr + 24, true);
  return Array.from(new Uint8Array(S.memory.buffer, data, len));
}
function text(ptr) { return Buffer.from(bytesAt(ptr)).toString('latin1'); }
function latin1(v) { return Buffer.from(bytesOf(v)).toString('latin1'); }
function list(ptr) {
  const view = new DataView(S.memory.buffer);
  const out = [];
  while (view.getInt32(ptr + 8, true) === 1) {
    out.push(text(view.getUint32(ptr + 16, true)));
    ptr = view.getUint32(ptr + 24, true);
  }
  assert.equal(view.getInt32(ptr + 8, true), 0, 'a list ends in Nil');
  return out;
}
// Option(Int) as compiled code reads it: null is None, an odd word is
// Some(word >> 1), and an even one an Int box (tag -14, the Int at byte 16)
// for an Int outside [-2^30, 2^30), which a 32-bit tagged word cannot hold.
function optInt(word) {
  if (word === 0) return null;
  if (word & 1) {
    const n = word >> 1;
    assert.ok(n >= -(2 ** 30) && n < 2 ** 30);
    return n;
  }
  const view = new DataView(S.memory.buffer);
  assert.equal(view.getInt32(word + 8, true), -14, 'an even Some(Int) word is an Int box');
  const n = view.getBigInt64(word + 16, true);
  assert.ok(n < -(1n << 30n) || n >= (1n << 30n), 'only an Int a tagged word cannot hold is boxed');
  return Number.isSafeInteger(Number(n)) ? Number(n) : n;
}

for (const [s, sep, want] of [
  ['12:34:-5', ':', ['12', '34', '-5']],
  ['a,b,,c,', ',', ['a', 'b', '', 'c', '']],
  [',a', ',', ['', 'a']],
  ['abc', ',', ['abc']],
  ['', ',', ['']],
  ['a--b---c', '--', ['a', 'b', '-c']],
  ['aaa', 'aa', ['', 'a']],
  ['ab', 'abc', ['ab']],
  ['', '', []],
  ['añ€😀b', '', ['a', 'ñ', '€', '😀', 'b']],
  [[0x61, 0xC3, 0x62, 0x80, 0xE2, 0x82], '', [[0x61], [0xC3], [0x62], [0x80], [0xE2], [0x82]]],
]) {
  assert.deepEqual(list(S.march_string_split(str(s), str(sep))), want.map(latin1),
                   `split ${JSON.stringify(s)} by ${JSON.stringify(sep)}`);
}

for (const [s, sep, want] of [
  ['12:34:5', ':', ['12', '34:5']],
  ['key = value', ' = ', ['key', 'value']],
  [':x', ':', ['', 'x']],
  ['x:', ':', ['x', '']],
  ['abc', ':', null],
  ['abc', '', null],
  ['', ':', null],
]) {
  const got = S.march_string_split_first(str(s), str(sep));
  if (want === null) { assert.equal(got, 0, `split_first ${s}`); continue; }
  const view = new DataView(S.memory.buffer);
  assert.deepEqual([text(view.getUint32(got + 16, true)), text(view.getUint32(got + 24, true))], want,
                   `split_first ${s}`);
}

for (const [fn, s, a, b, want] of [
  ['replace', 'a-b-c', '-', '+', 'a+b-c'],
  ['replace', 'abc', 'x', 'y', 'abc'],
  ['replace', 'abc', '', 'y', 'abc'],
  ['replace', 'abc', 'abc', '', ''],
  ['replace_all', 'a-b-c', '-', '+', 'a+b+c'],
  ['replace_all', 'a-b-c', '-', '', 'abc'],
  ['replace_all', 'aaaa', 'aa', 'b', 'bb'],
  ['replace_all', 'aaa', 'aa', 'bcd', 'bcda'],
  ['replace_all', 'abc', '', 'y', 'abc'],
  ['replace_all', '', 'a', 'b', ''],
  ['replace_all', 'x.y.z', '.', '::', 'x::y::z'],
]) {
  assert.equal(text(S[`march_string_${fn}`](str(s), str(a), str(b))), want, `${fn} ${s}`);
}

for (const [fn, s, want] of [
  ['to_lowercase', 'Hello, WORLD z@[`{', 'hello, world z@[`{'],
  ['to_uppercase', 'Hello, world z@[`{', 'HELLO, WORLD Z@[`{'],
  ['to_lowercase', 'ÀÉ', 'ÀÉ'],
  ['to_uppercase', 'àé', 'àé'],
  ['to_uppercase', '', ''],
  ['trim', ' \t\r\n x y \n', 'x y'],
  ['trim', '   ', ''],
  ['trim', '', ''],
  ['trim', '\vx\f', '\vx\f'],
  ['trim_start', '  x  ', 'x  '],
  ['trim_end', '  x  ', '  x'],
  ['reverse', 'abc', 'cba'],
  ['reverse', '', ''],
]) {
  assert.equal(text(S[`march_string_${fn}`](str(s))), latin1(want), `${fn} ${JSON.stringify(s)}`);
}
// A result is a copy: the argument is not changed, and not returned.
const original = str('  MiXed  ');
for (const fn of ['to_lowercase', 'to_uppercase', 'trim', 'reverse']) {
  assert.notEqual(S[`march_string_${fn}`](original), original, fn);
  assert.equal(text(original), '  MiXed  ', fn);
}

for (const [s, n, want] of [['ab', 3n, 'ababab'], ['ab', 1n, 'ab'], ['ab', 0n, ''], ['ab', -2n, ''], ['', 5n, '']]) {
  assert.equal(text(S.march_string_repeat(str(s), n)), want, `repeat ${s} ${n}`);
}
assert.throws(() => S.march_string_repeat(str('abcdefgh'), 1n << 61n), WebAssembly.RuntimeError);

for (const [fn, s, w, fill, want] of [
  ['pad_left', '7', 3n, '0', '007'],
  ['pad_left', '1234', 3n, '0', '1234'],
  ['pad_left', 'x', 4n, '', '   x'],
  ['pad_left', 'x', 3n, 'ab', 'aax'],
  ['pad_left', 'x', -1n, '0', 'x'],
  ['pad_right', '7', 3n, '.', '7..'],
  ['pad_right', '', 2n, '-', '--'],
  ['pad_right', 'abc', 3n, '-', 'abc'],
]) {
  assert.equal(text(S[`march_string_${fn}`](str(s), w, str(fill))), want, `${fn} ${s}`);
}

assert.equal(S.march_string_grapheme_count(str('añ€😀')), 4n);
assert.equal(S.march_string_grapheme_count(str('')), 0n);

for (const [fn, s, sub, want] of [
  ['index_of', 'a:b:c', ':', 1],
  ['index_of', 'a:b:c', 'c', 4],
  ['index_of', 'abc', 'abc', 0],
  ['index_of', 'abc', 'x', null],
  ['index_of', 'ab', 'abc', null],
  ['index_of', 'abc', '', 0],
  ['index_of', '', '', 0],
  ['last_index_of', 'a:b:c', ':', 3],
  ['last_index_of', 'a:b:c', 'a', 0],
  ['last_index_of', 'aaa', 'aa', 1],
  ['last_index_of', 'abc', 'x', null],
  ['last_index_of', 'ab', 'abc', null],
  ['last_index_of', 'abc', '', 3],
]) {
  assert.equal(optInt(S[`march_string_${fn}`](str(s), str(sub))), want, `${fn} ${s} ${sub}`);
}

for (const [s, want] of [
  ['0', 0], ['42', 42], ['-42', -42], ['+7', 7], ['007', 7], ['-0', 0],
  ['1073741823', 1073741823], ['-1073741824', -1073741824],
  // Past the 31 bits a wasm32 tagged word holds: a boxed Some.
  ['1073741824', 1073741824], ['-1073741825', -1073741825], ['3000000000', 3000000000],
  ['4611686018427387903', 4611686018427387903n], ['-4611686018427387904', -4611686018427387904n],
  // One grammar on every backend (test/native/string_to_int_grammar.march):
  // the whole string is [+-]?[0-9]+, so no whitespace on either side.
  ['  12', null], ['\t\n3', null], ['12\u0000abc', null], ['1_000', null],
  ['', null], ['-', null], ['+', null], ['12 ', null], ['1 2', null], ['12a', null],
  ['a12', null], ['1.5', null], ['--1', null], ['0x10', null], ['0b11', null], ['1e3', null],
  // Out of March's Int range on every target.
  ['4611686018427387904', null], ['-4611686018427387905', null], ['99999999999999999999999999', null],
  // 20 digits whose value wraps a 64-bit accumulator.
  ['18446744073709551620', null], ['18446744073709551617', null],
  ['-18446744073709551620', null], ['20000000000000000000', null],
]) {
  assert.equal(optInt(S.march_string_to_int(str(s))), want, `to_int ${JSON.stringify(s)}`);
}

// string_to_float: the JS runtime's function is the reference for which strings
// are accepted and for the value (test/native/string_to_float_grammar.march pins
// it to the native runtime); both must give the same bits.
function toFloat(s) {
  const cell = S.march_string_to_float(str(s));
  const view = new DataView(S.memory.buffer);
  if (view.getInt32(cell + 8, true) === 0) return null;
  return S.march_unbox_float(view.getUint32(cell + 16, true));
}
(async () => {
  const reference = (await import(process.argv[3])).march_string_to_float;
  const cases = [
    '0', '-0', '0.0', '.5', '5.', '1.5', '-2.25', '+3.75', ' \t1e3', '1E3', '1e+3', '1e-3',
    '0.1', '0.2', '0.3', '3.141592653589793', '2.718281828459045', '123456789012345678',
    '9007199254740992', '9007199254740993', '9007199254740994', '9007199254740995',
    '1e22', '1e23', '8.5e22', '1e-22', '1e-23', '123456789e-30', '0.000001', '1e15', '1e16',
    '1.7976931348623157e308', '1.7976931348623158e308', '1.7976931348623159e308', '1e309', '1e400',
    '2.2250738585072014e-308', '2.2250738585072011e-308', '2.2250738585072009e-308',
    '4.9406564584124654e-324', '5e-324', '3e-324', '2.4703282292062327e-324',
    '2.4703282292062328e-324', '2.47032822920623272e-324', '1e-324', '1e-400', '0e999999999', '1e99999999999',
    '0.' + '0'.repeat(400) + '1', '1' + '0'.repeat(400), '1' + '0'.repeat(300) + '.5',
    '9'.repeat(900), '0.' + '9'.repeat(900), '1.' + '0'.repeat(850) + '1',
    '9007199254740993.' + '0'.repeat(820) + '1', '4503599627370496.5', '4503599627370497.5',
    '4503599627370496.5' + '0'.repeat(800) + '1',
    'inf', 'INF', '-inf', 'Infinity', '-iNfInItY', 'nan', 'NaN', '-nan', 'nan(1)', 'nan(abc_9)', 'nan()',
    '0x1p0', '0x1.8p1', '0X.8P-1', '0x10', '0xA.8', '-0x1p-1074', '0x1p-1075', '0x1.0000000000001p-1075',
    '0x1.fffffffffffffp1023', '0x1.fffffffffffff8p1023', '0x1p1024', '0x1.00000000000008p0',
    '0x1.00000000000018p0', '0x1.000000000000080000001p0', '0x0p0', '0x.0p5', '0x' + 'f'.repeat(900),
    // Rejected.
    '', ' ', '+', '-', '.', 'e5', '1e', '1e+', '1.5 ', '1.5x', '1,5', '1_000', '--1', '1.2.3', 'in', 'infin',
    'infinityx', 'na', 'nan(', 'nan(1 )', 'nan)', '0x', '0x.', '0xp1', '0x1p', '0b1', '1f', 'true',
  ];
  // Random decimals, biased to the hard regions: 17 digits and more, exponents
  // near both ends of the range.
  let seed = 0x9e3779b9;
  const rand = (n) => { seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0; return seed % n; };
  for (let i = 0; i < 4000; i++) {
    let digits = '';
    for (let n = 1 + rand(i % 3 === 0 ? 40 : 19); n > 0; n--) digits += String(rand(10));
    const point = rand(digits.length + 1);
    const body = rand(3) === 0 ? digits : digits.slice(0, point) + '.' + digits.slice(point);
    const exp = i % 4 === 0 ? -290 - rand(60) : i % 4 === 1 ? 270 + rand(45) : rand(61) - 30;
    cases.push((rand(2) ? '-' : '') + body + (rand(4) === 0 ? '' : 'e' + exp));
  }
  let accepted = 0;
  for (const s of cases) {
    const want = reference(s);
    const got = toFloat(s);
    const shown = s.length > 60 ? `${s.slice(0, 60)}… (${s.length} bytes)` : JSON.stringify(s);
    if (want.$ === 'None') { assert.equal(got, null, `to_float rejects ${shown}`); continue; }
    accepted++;
    assert.notEqual(got, null, `to_float accepts ${shown}`);
    if (Number.isNaN(want._0)) assert.ok(Number.isNaN(got), `to_float ${shown}`);
    else assert.ok(Object.is(got, want._0), `to_float ${shown}: got ${got}, want ${want._0}`);
  }
  assert.ok(accepted > 4000);
  console.log('wasm32 array ownership, host trigonometry, checked arithmetic, numeric support and string builtins passed');
})().catch((err) => { console.error(err); process.exit(1); });
JS

# ── A compiled program: the same answer natively and on wasm32 ─────────────
# The runtime cases above call the builtins directly. This checks that compiled
# code reads what they return (lists, tuples, the option forms): the program
# folds every result into one number through a C function, natively and in the
# browser build.
march=${MARCH_BIN:-$PWD/_build/default/bin/main.exe}
if [ ! -x "$march" ]; then
    echo "skipped: no compiler at $march, so the native-vs-wasm32 program was not run"
    exit 0
fi
export MARCH_RUNTIME_DIR="$PWD/runtime" MARCH_STDLIB="$PWD/stdlib" HOME="$scratch/home"
mkdir -p "$scratch/home" "$scratch/program"
cd "$scratch/program"
cat > strings.march <<'MARCH'
mod WasmStrings do
  needs Ffi
  needs IO.Foreign

  extern "bridge" : Cap(Ffi) do
    fn record(x : Int) : Unit = "wasm_strings_record"
  end

  pfn num(s : String) : Int do
    match string_to_int(string_trim(s)) do
      Some(n) -> n
      None -> 0 - 1000000
    end
  end

  pfn fold(xs : List(String), acc : Int) : Int do
    match xs do
      Nil -> acc
      Cons(x, rest) -> fold(rest, acc * 31 + num(x))
    end
  end

  pfn at(o : Option(Int)) : Int do
    match o do
      Some(i) -> i
      None -> 0 - 1
    end
  end

  fn main() : Unit needs IO.Foreign do
    record(fold(string_split(" 12 :34: -5", ":"), 7))
    record(fold(string_split("1,x,,3", ","), 1))
    record(List.length(string_split("añ€b", "")))
    record(match string_split_first("width=1024", "=") do
      Some((k, v)) -> string_byte_length(k) * 100000 + num(v)
      None -> 0 - 1
    end)
    record(match string_split_first("no separator", "=") do
      Some(_) -> 1
      None -> 0
    end)
    record(match string_to_float(string_pad_right("2.5e", 5, "3")) do
      Some(f) -> float_to_int(f *. 2.0)
      None -> 0 - 1
    end)
    record(match string_to_float("2.5 ") do
      Some(_) -> 1
      None -> 0
    end)
    let shout = string_replace_all(string_to_uppercase("a-b-c"), "-", "::")
    record(string_byte_length(shout) + at(string_index_of(shout, "B")) * 10 + at(string_last_index_of(shout, "::")) * 100)
    record(if shout == "A::B::C" do 1 else 0 end)
    record(if string_reverse(string_repeat(string_to_lowercase("Ab"), 2)) == "baba" do 1 else 0 end)
    record(at(string_index_of(shout, "z")) + at(string_to_int("12a")))
    record(if string_replace(string_pad_left(string_trim_start("  7 "), 4, "0"), " ", "!") == "007!" do 1 else 0 end)
    record(if string_trim_end("x \n") == "x" do 1 else 0 end)
  end
end
MARCH
cat > bridge.c <<'C'
#include <stdint.h>
static uint64_t result = 17;
static void mix(int64_t x) { result = result * 1000003u + (uint64_t)x; }
#ifdef __wasm__
static int64_t seen[256];
static int32_t seen_count;
void wasm_strings_record(int64_t x) { mix(x); if (seen_count < 256) seen[seen_count++] = x; }
__attribute__((export_name("result")))
int64_t browser_result(void) { return (int64_t)result; }
__attribute__((export_name("recorded_count")))
int32_t browser_recorded_count(void) { return seen_count; }
__attribute__((export_name("recorded")))
int64_t browser_recorded(int32_t i) { return seen[i]; }
#else
#include <inttypes.h>
#include <stdio.h>
void wasm_strings_record(int64_t x) { mix(x); printf("%" PRId64 " -> %" PRId64 "\n", x, (int64_t)result); }
#endif
C
"$march" --compile --ffi-c bridge.c strings.march -o strings_native > compile.log 2>&1 \
    || { cat compile.log; exit 1; }
"$march" --compile --target wasm32-unknown-unknown --opt 2 --ffi-c bridge.c strings.march \
    -o strings.wasm > compile.log 2>&1 || { cat compile.log; exit 1; }
native=$(./strings_native | tail -1 | sed 's/.* -> //')
browser=$(node -e '
const fs = require("node:fs");
const { exports } = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync("strings.wasm")));
exports._start();
console.log(String(exports.result()));')
if [ -z "$native" ] || [ "$native" != "$browser" ]; then
    echo "a string-parsing program gives $native natively and $browser on wasm32" >&2
    ./strings_native >&2
    exit 1
fi
echo "a compiled string-parsing program gives the same result natively and on wasm32"

# ── Ints in pointer slots: the same answer natively and on wasm32 ──────────
# A uniform pointer slot (a List head, an Option(Int) Some, a generic field,
# an erased fn's argument or result) is 32 bits on wasm32, so a tagged word
# holds 31 bits: an Int outside [-2^30, 2^30) is boxed there. The two runs
# must record the same values, one by one.
cat > ints.march <<'MARCH'
mod WasmInts do
  needs Ffi
  needs IO.Foreign

  extern "bridge" : Cap(Ffi) do
    fn record(x : Int) : Unit = "wasm_strings_record"
  end

  type Pair(a, b) = Pair(a, b)
  derive Eq, Hash, Show for Pair
  type Id = Id(Int)
  derive Eq, Hash for Id

  pfn wrap(n : Int, keep : Bool) : Option(Int) do
    if keep do Some(n * 3) else None end
  end
  pfn pick(xs : List(Option(Int)), acc : Int) : Int do
    match xs do
      Nil -> acc
      Cons(Some(v), rest) -> pick(rest, acc + v)
      Cons(None, rest) -> pick(rest, acc)
    end
  end
  pfn sum(xs : List(Int), acc : Int) : Int do
    match xs do
      Nil -> acc
      Cons(x, rest) -> sum(rest, acc + x)
    end
  end
  pfn ident(x : a) : a do x end
  pfn apply(f : a -> b, x : a) : b do f(x) end
  pfn triple(n : Int) : Int do n * 3 end
  pfn bit(b : Bool) : Int do if b do 1 else 0 end end

  fn main() : Unit needs IO.Foreign do
    -- The table of specs/progress/2026-12-16-wasm32-option-int-31-bits.md.
    record(pick([wrap(1000000000, true), wrap(5, false), wrap(7, true)], 0))
    record(sum([3000000000, 4000000000000, 0 - 5000000000], 0))
    record(match wrap(4000000000000, true) do
      Some(v) -> v
      None -> 0
    end)
    let (a, _) = (5000000000, 1)
    record(a)
    -- The edges of a tagged word and of Int.
    let edges = [1073741823, 1073741824, 0 - 1073741824, 0 - 1073741825,
                 4611686018427387903, 0 - 4611686018427387903 - 1]
    record(List.fold_left(edges, 0, fn (acc, x) -> acc * 7 + x % 1000003))
    record(List.fold_left(List.map(edges, fn x -> x / 2), 0, fn (acc, x) -> acc + x % 1000))
    -- Erased generic fns and closures, a named fn as a closure.
    let big = 5000000000
    record(ident(big) + 1)
    record(apply(triple, big))
    record(apply(fn x -> x - 1, big))
    record(match List.find(edges, fn x -> x == 4611686018427387903) do
      Some(v) -> v
      None -> 0
    end)
    -- Equality, hashing and Show of a boxed Int: two equal Ints in
    -- different boxes are equal and hash the same.
    let other = string_to_int("5000000000")
    record(bit(Some(big) == other))
    record(bit(Some(big + 1) != other))
    record(bit([big, 2] == [5000000000, 2]))
    record(bit((big, big) == (5000000000, 5000000000)))
    record(bit(Pair(big, "s") == Pair(5000000000, "s")))
    record(bit(Id(big) == Id(5000000000)))
    record(bit(hash(Pair(big, 1)) == hash(Pair(5000000000, 1))))
    record(bit(hash(Some(big)) == hash(other)))
    record(bit(hash([big]) == hash([5000000000])))
    record(bit(hash(Id(big)) == hash(Id(5000000000))))
    record(bit(show(Pair(big, 0 - big)) == "Pair(5000000000, -5000000000)"))
    record(bit(show([big, 7]) == "[5000000000, 7]"))
  end
end
MARCH
"$march" --compile --ffi-c bridge.c ints.march -o ints_native > compile.log 2>&1 \
    || { cat compile.log; exit 1; }
"$march" --compile --target wasm32-unknown-unknown --opt 2 --ffi-c bridge.c ints.march \
    -o ints.wasm > compile.log 2>&1 || { cat compile.log; exit 1; }
./ints_native > ints_native.out
node -e '
const fs = require("node:fs");
const { exports } = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync("ints.wasm")));
exports._start();
for (let i = 0; i < exports.recorded_count(); i++) console.log(String(exports.recorded(i)));' > ints_wasm.out
sed 's/ -> .*//' ints_native.out > ints_native.values
if [ ! -s ints_native.values ] || ! cmp -s ints_native.values ints_wasm.out; then
    echo "an Int program records different values natively (left) and on wasm32 (right):" >&2
    paste ints_native.values ints_wasm.out >&2
    exit 1
fi
if grep -q '^0$' ints_native.values; then
    echo "an equality, hash or Show case of the Int program is false natively:" >&2
    cat ints_native.out >&2
    exit 1
fi
echo "a compiled program with Ints past 31 bits in pointer slots gives the same result natively and on wasm32"

# ── Atoms and hashes: the same answer natively and on wasm32 ───────────────
# A nullary atom is its 64-bit name hash cut to a 32-bit pointer on wasm32: a
# match compared the cut word with the full hash and always took its default
# arm, `show` printed ":<atom>" and `hash` used the cut word. Every primitive's
# `hash` differed from the native one too.
cat > atoms.march <<'MARCH'
mod WasmAtoms do
  needs Ffi
  needs IO.Foreign

  extern "bridge" : Cap(Ffi) do
    fn record(x : Int) : Unit = "wasm_strings_record"
  end

  pfn bit(b : Bool) : Int do if b do 1 else 0 end end
  pfn pick(n : Int) : Atom do if n == 0 do :ok else :other end end
  pfn arm(a : Atom) : Int do
    match a do
      :ok -> 1
      :other -> 2
      :pay(n) -> n + 10
      :xs(ys) -> List.length(ys)
      _ -> 3
    end
  end
  pfn nullary_arm(a : Atom) : Int do
    match a do
      :other -> 1
      :ok -> 2
      _ -> 3
    end
  end
  type Shape = Dot | Circle(Int) | Rect(Int, String, Float)
  type Box(a) = Box(a)
  type Id = Id(Int)
  -- Shown the same, and hashed as shown.
  pfn shows(a : Atom, s : String) : Unit do
    record(bit(to_string(a) == s))
    record(hash(a))
  end

  fn main() : Unit do
    record(hash(5))
    record(hash(0 - 7))
    record(hash(5000000000))
    record(hash("abc"))
    record(hash(""))
    record(hash(1.5))
    record(hash(true))
    record(hash([1, 2]))
    record(hash((:ok, 1)))
    record(hash([:ok, :other]))
    record(arm(pick(0)))
    record(arm(pick(1)))
    record(arm(:unlisted))
    record(arm(:pay(4)))
    record(arm(:xs([1, 2])))
    record(nullary_arm(pick(0)))
    record(nullary_arm(pick(1)))
    record(nullary_arm(:pay(4)))
    shows(pick(0), ":ok")
    shows(pick(1), ":other")
    shows(:pay(1), "pay(1)")
    shows(:pay(5000000000, 0 - 3), "pay(5000000000, -3)")
    shows(:pay(true, "a\n\"b", ()), "pay(true, \"a\\n\\\"b\", ())")
    shows(:pay(1.5, :ok, :inner(2)), "pay(1.5, :ok, inner(2))")
    shows(:q([1, 0 - 2, 5000000000]), "q([1, -2, 5000000000])")
    shows(:q(["a", "b"], []), "q([\"a\", \"b\"], [])")
    shows(:t((1, "x", (true, 5000000000))), "t((1, \"x\", (true, 5000000000)))")
    shows(:o(Some(5000000000), Some("s")), "o(Some(5000000000), Some(\"s\"))")
    let none : Option(Int) = None
    shows(:o(none, None, [none, Some(3)]), "o(None, None, [None, Some(3)])")
    shows(:o(Some(1.5)), "o(Some(1.5))")
    shows(:s([Dot, Circle(5000000000)], Rect(1, "r", 2.5)), "s([Dot, Circle(5000000000)], Rect(1, \"r\", 2.5))")
    shows(:b(Box(Box(7)), Id(5000000000)), "b(Box(Box(7)), Id(5000000000))")
    shows(:r({ a: 5000000000, b: [1.5], c: :k }), "r({ a: 5000000000, b: [1.5], c: :k })")
    shows(:e(Ok([1]), (:in([2]), ())), "e(Ok([1]), (in([2]), ()))")
    let zero = 0.0 *. -1.0
    record(bit(hash(:z(0.0)) == hash(:z(zero))))
    record(bit(pick(0) == :ok))
    record(bit(pick(0) != :other))
    record(bit(:pay(1) == :pay(1)))
    record(bit(:pay(5000000000) == :pay(5000000000)))
    record(bit(:pay("a", 1.5, :in(true)) == :pay("a", 1.5, :in(true))))
    record(bit(:z(0.0) == :z(zero)))
    record(bit(:q([1, 5000000000]) == :q([1, 5000000000])))
    record(bit(:q([1, 2]) != :q([1, 3])))
    record(bit(:q([1, 2]) != :q([1])))
    record(bit(:o(none) == :o(None)))
    record(bit(:o(Some(0 - 1)) != :o(none)))
    record(bit(:s(Rect(1, "r", 2.5), Dot) == :s(Rect(1, "r", 2.5), Dot)))
    record(bit(:s(Circle(1)) != :s(Circle(2))))
    record(bit(:b(Box("x")) == :b(Box("x"))))
    record(bit(:r({ a: 1, b: "z" }) == :r({ a: 1, b: "z" })))
    record(bit(:r({ a: 1, b: "z" }) != :r({ a: 1, b: "y" })))
    record(bit(:t((1, "x")) != :t([1])))
    record(bit(hash(:q([1, 2])) != hash(:q([3, 4]))))
    record(bit(:pay(1) != :pay(2)))
    record(bit(:pay("a") != :pay("b")))
    record(bit(:pay(1) != :pay(true)))
    record(bit(:pay(1) != :xs(1)))
    record(bit((1, :pay(1)) == (1, :pay(1))))
  end
end
MARCH
"$march" --compile --ffi-c bridge.c atoms.march -o atoms_native > compile.log 2>&1 \
    || { cat compile.log; exit 1; }
"$march" --compile --target wasm32-unknown-unknown --opt 2 --ffi-c bridge.c atoms.march \
    -o atoms.wasm > compile.log 2>&1 || { cat compile.log; exit 1; }
./atoms_native | sed 's/ -> .*//' > atoms_native.values
node -e '
const fs = require("node:fs");
const { exports } = new WebAssembly.Instance(new WebAssembly.Module(fs.readFileSync("atoms.wasm")));
exports._start();
for (let i = 0; i < exports.recorded_count(); i++) console.log(String(exports.recorded(i)));' > atoms_wasm.out
if [ ! -s atoms_native.values ] || ! cmp -s atoms_native.values atoms_wasm.out; then
    echo "an atom program records different values natively (left) and on wasm32 (right):" >&2
    paste atoms_native.values atoms_wasm.out >&2
    exit 1
fi
if grep -q '^0$' atoms_native.values; then
    echo "an equality or Show case of the atom program is false natively:" >&2
    cat atoms_native.values >&2
    exit 1
fi
echo "a compiled atom program matches, shows, compares and hashes the same natively and on wasm32"
