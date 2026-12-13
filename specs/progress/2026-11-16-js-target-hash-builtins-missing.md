`[P2]` JS target: `hash` has no implementation (`march_hash_int` & co.)

Found 2026-11-16 while fixing `compare`/`hash` passed as values
(`specs/progress/2026-11-11-compiled-builtin-passed-as-value-undefined-symbol.md`).
Unrelated to that fix: it reproduces on main before it, with a direct call.

```march
mod Main do
  needs IO.Console
  fn main(_c : Cap(IO.Console)) do
    println(int_to_string(hash(7)))
  end
end
```

Interpreted and native compiled: prints a hash. `--target js`:

```
error: builtin `march_hash_int` has no JavaScript-target implementation (called from main (h1.march:3)).
```

So every `Hamt` and every `Hash`-keyed structure fails to build for the browser. Fix: map the
`march_hash_{int,float,string,bool}` builtins in `lib/tir/js_emit.ml` to helpers in
`runtime/march_runtime.mjs` that return the same values as the C runtime (the interpreter, native
and JS must agree when a hash is printed or used for ordering), and add a JS case to the
test that pins `hash` output.

## Decision (2026-11-23, owner)

Option 2 below, decided by the owner on 2026-11-23 after BigInt alone turned out not to fit:
compute each hash with BigInt on the JS target, exactly as the C runtime does, then fold the 62-bit
result into the exact JS integer range there only (for example `BigInt.asIntN(53, h)`, or XOR the
high bits into the low 53 before narrowing; choose one in the fix and document it). Native and
interpreted `hash` values do not change. JS `hash` values differ from native ones, which matters
only if a hash is stored or sent between engines; say so in the builtin reference and in
`specs/lang/type-system.md`'s JS Int section. The test that pins hash output gets a JS half that
pins the folded values.

Why not BigInt alone: the JS target stores an Int in a JS double, exact only within ±(2^53 − 1),
and an Int result outside that range throws (`__int_result` in `runtime/march_runtime.mjs`), so a
62-bit hash cannot be returned as an Int. The options considered were:
1. Mask `hash` to 53 bits or fewer on every engine. JS can then return the same values, but hash
   values change everywhere, including `Hamt`'s layout and iteration order.
2. Compute in BigInt on JS and fold the result into the safe range there only. JS stays usable,
   and its hash values differ from native ones (they are never compared across engines unless
   one is serialized).
3. Make the JS target's Int a BigInt. That is a change to the whole target, not to this
   builtin.

## Fixed (2026-12-12)

Option 2 as decided. `runtime/march_runtime.mjs` gains `march_hash_int`,
`march_hash_float`, `march_hash_string` and `march_hash_bool`: the splitmix64 finalizer,
the same over the IEEE bits (`DataView.getBigUint64`), and FNV-1a 64 over the string's
UTF-8 bytes (the byte view, so raw byte strings hash their bytes), each in BigInt with the
62-bit mask, exactly as `runtime/march_runtime.c`. `lib/tir/js_emit.ml` maps the four
names to them.

The fold, chosen here: `(h ^ (h >> 53)) & (2^53 - 1)`, a value in [0, 2^53 - 1]. A native
hash below 2^53 (`hash(false)`, `hash(true)`, `hash(0)`) is unchanged; others differ.
Documented in `specs/lang/type-system.md` ("Int on the JavaScript target") and
`specs/lang/interfaces.md` (`Hash`), regenerated into `docs/`.

Test: `test_hash_primitives_pinned` (`test/test_codegen.ml`) pins nine hashes on the
interpreter and compiled code and their folded values under node (the folded values
checked independently in Python). Before the fix the JS build failed with "builtin
`march_hash_int` has no JavaScript-target implementation". A 500-key `Hamt` with string
keys now builds and runs the same on all three engines.
