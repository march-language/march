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
