# Browser wasm32 runtime: numeric support for pure-March libraries

**Found by** building the Vigil anomaly-detection library (`augur-ml/vigil`,
pure March, stdlib only) with `forge build --target wasm32-unknown-unknown`.
The link failed on 14 symbols the freestanding runtime did not define:
`march_alloc_float`, `march_unbox_float`, `march_panic_user`,
`native_float_arr_{make,get,set,length,from_list,to_list}`,
`native_int_arr_{get,from_list}`, `__multi3`, `log` and `cos`.

**Added to `runtime/march_runtime_wasm.c`:**

- Float boxes with the native layout (header, tag -3, double at byte 16).
- `NativeFloatArr` and `NativeIntArr` make/get/set/length/from_list/to_list,
  with the native header (tag -6, length at 16, kind at 24, data at 32).
  List(Int) elements are pointer-width tagged immediates on wasm32; List(Float)
  elements are Float boxes. Out-of-range indexes trap.
- Setters: a sole owner (count 1) is updated in place and a shared array
  copied, as natively. (Every object is counted since
  2026-11-30-record-array-set-in-place-everywhere.md; before, without
  `MARCH_WASM_ARRAY_RC` every setter copied, as nothing said whether an array
  was shared.)
- `march_panic_user` traps, like `march_panic`.
- `__multi3`: LLVM calls it for the i128 product that checked `Int`
  multiplication widens to, and compiler-rt is not linked. Built from 64-bit
  pieces; the `__int128` values are only split and joined.
- `MARCH_WASM_HOST_MATH` now routes every `Math` function without a Wasm
  instruction to a `math.<name>` host import (JavaScript's `Math` names;
  `exp2` is `2 ** x`), not only `sin`/`cos`. Unreached wrappers add no import.

**Tests:** `scripts/test-wasm-runtime.sh` builds two numeric variants (with
and without array counts) plus a C probe that builds Lists the way compiled
code does, and checks Float boxing, array get/set/bounds, copy versus in-place
setters, list round trips, `__multi3` against BigInt products (including
negative and 2^62-scale operands), host `log`, and that a user panic traps.

**End to end:** Vigil's `scripts/wasm_smoke.sh` replays a fixed simulated
group interpreted, compiled native and as browser wasm32 under Node and
requires identical flag counts and p-value checksum.

**Not done:** the wasm runtime's string helpers are still partly stubs
(`march_string_split` returns an empty list, `march_string_to_float` None,
trim/replace/case are identity). A library that parses text in the browser,
such as restoring a JSON snapshot, needs them; tracked separately.
