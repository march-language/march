# `[P2]` wasm32: `Some(n)` of an `Option(Int)` keeps only 31 bits (2026-12-16)

Found while replacing the wasm32 runtime's string stubs
(`specs/progress/2026-12-16-wasm-runtime-string-builtins.md`).

`Option(Int)` uses the niche representation: None is the null pointer, `Some(n)` is the
tagged word `(n << 1) | 1` stored in a pointer. On wasm32 a pointer is 32 bits, and the
emitted IR reads the payload with `trunc i64 %raw to i32; ashr i32 %x, 1; sext` (see
`--emit-llvm --target wasm32-unknown-unknown` on any `match` over an `Option(Int)`). So
an `Int` outside `[-2^30, 2^30)` does not survive a trip through `Some`: on a 64-bit
target it has 63 bits.

Seen from the runtime side: `string_to_int("3000000000")` cannot return its value on
wasm32, and returns None there (a wrong number would be worse).

Compiled code that builds the `Some` itself is cut silently. Repro (2026-12-16), with a C
function `record` that folds its argument into an exported number:

```march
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
-- record(pick([wrap(1000000000, true), wrap(5, false), wrap(7, true)], 0))
```

Native records 3000000021. `--target wasm32-unknown-unknown` records a different number
(the folded result was 869516424 where native gives 3017000072): no trap, no diagnostic.

Options: box `Option(Int)` on 32-bit targets (as `Option(Float)` is boxed everywhere), or
give the niche word 64 bits there. Either is a representation change in `lib/tir`
(`kind.ml`, the niche arms of `llvm_emit`), and the wasm runtime's `wasm_some_int` must
follow. A test: `scripts/test-wasm-runtime.sh`'s `to_int` cases list three values that
are None on wasm32 only because of this.

## Wider than `Option(Int)` (checked 2026-12-20)

Built and run here with clang's wasm32 target and node (the harness of
`scripts/test-wasm-runtime.sh`, extended to record several values). Every `Int`
that passes through a pointer-typed slot keeps 31 bits on wasm32, not only the
`Option(Int)` niche:

| program (folded through `record`) | native | wasm32 |
|---|---|---|
| the `pick`/`wrap` repro above | 3000000021 | 852516373 |
| `sum([3000000000, 4000000000000, 0 - 5000000000], 0)` (a `List(Int)`) | 3998000000000 | -614552576 |
| `match wrap(4000000000000, true) do Some(v) -> v ... end` | 12000000000000 | -138625024 |
| `let (a, _) = (5000000000, 1)` (a tuple) | 5000000000 | 5000000000 |

`Cons`'s head is a type-variable field, so it is stored as a `ptr` (`load ptr,
ptr %fp, align 8` from an 8-byte slot): on wasm32 that is the 32-bit tagged
word, whatever the slot width. The same holds for every value an erased
generic fn takes or returns, since those are `ptr` SSA values.

So boxing `Option(Int)` on 32-bit targets (the first option above) fixes the
niche case and leaves lists, generic containers and generic fns cutting Ints.
The general fix is a representation decision for the uniform pointer slot on
32-bit targets: box an `Int` outside `[-2^30, 2^30)` when it enters a `ptr`
slot (coerce i64 -> ptr allocates, ptr -> i64 loads when the word is even;
drop glue for concrete `Int` fields must then free the box), or make the
uniform slot 64 bits there. Either touches `Llvm_ctx.coerce`, the untag
paths (`emit_untag_shift`), Kind's niche rules and the wasm runtime. Left open
for that decision (lane B of the 2026-12-20 todo sweep).

Decision 2026-12-20: option A, box out-of-range Ints on 32-bit targets.

## Fixed (2026-12-20)

On wasm32 an `Int` outside `[-2^30, 2^30)` is boxed when it enters a uniform
pointer slot; smaller Ints stay tagged words. The uniform slot stays 32 bits.
Native (64-bit) codegen is unchanged: `scripts/oracle-base.sh ir` against the
merge-base reports no IR diff.

- **Box.** 24 bytes: header, tag `MARCH_INT_BOX_TAG` (-14), the Int at byte 16
  (`march_box_int` in `runtime/march_runtime_wasm.c`, the Float box's layout).
- **Coercions.** `Llvm_builtins.wasm32_int_slot_helpers` defines two
  `alwaysinline` IR helpers in every wasm32 module. `march_wasm_tag_int`
  (i64 -> ptr) normalises to 63 bits, tags a value that fits and calls
  `march_box_int` for one that does not. `march_wasm_untag_int` (ptr -> i64)
  sign-extends an odd word from 32 bits; for an even word it calls
  `march_unbox_int_slot`, which reads a box (checked by its tag) and keeps any
  other even word verbatim (a heap pointer read through a scalar view, the
  erased-i64 law `Llvm_ctx.emit_untag_scalar` documents). Every tag and untag
  site goes through them on wasm32: `Llvm_ctx.coerce`'s i64/ptr arms,
  `emit_tag_scalar` (newtype and niche construction), `emit_untag_known_scalar`
  (newtype and niche matches) and `Llvm_calls.clo_wrap_define` (a named fn's
  closure trampoline). The pointer-width `ashr i32` in `emit_untag_shift` is
  gone; that helper is 64-bit only now.
- **Niche.** No Kind rule changes: `Some(n)` is still the slot word, and a box
  is never null, so `None = null` still holds.
- **Equality and hashing.** `Llvm_eq` compared the raw slot words of a generic
  field, a tuple field, a niche `Some` and an Int newtype. On wasm32 it now
  untags both sides first, so two equal Ints in different boxes are `==`.
  Derived `hash`, `compare` and `show` read fields through `coerce`, so they
  see the Int, not the box.
- **Runtime.** `wasm_some_int` (`string_to_int`, `index_of`,
  `last_index_of`) returns a box for an Int that does not fit a tagged word,
  instead of None; `native_int_arr_from_list` / `to_list` read and build slot
  words through `wasm_slot_int` / `wasm_int_slot`.
- **Ownership.** A box is not released on a count, and needs no Perceus or
  drop-glue owner: the wasm32 runtime frees nothing on a count
  (`march_free` is a no-op; the default bump allocator reclaims nothing, and
  the opt-in tracing heap, `march_wasm_heap.c`, reclaims a box like a Float
  box once nothing points at it, since it is an atomic block). A box is never
  written after it is built, so sharing one is safe, and FBIP never reuses
  one (it reuses only cells it matched on).

Tests: `scripts/test-wasm-runtime.sh` builds a second compiled program
(`ints.march`) natively and for wasm32 and requires the same values, one by
one: the repro table above, the tagged-word and Int edges, erased generic fns
and closures, and `==`, `hash` and `show` of boxed Ints. Its `to_int` cases
now require `1073741824`, `-1073741825`, `3000000000` and both Int extremes to
round-trip (they were None on wasm32). Checked red: with
`march_unbox_int_slot` reading no box, several of the program's values differ.
`test/test_codegen.ml`'s `wasm32_signed_immediates` pins the helpers for both
wasm32 triples and the 64-bit shift for wasm64. The wasm32-wasi target was
checked at the IR level only (no wasi-sdk here).
