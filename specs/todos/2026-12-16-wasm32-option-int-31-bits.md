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
