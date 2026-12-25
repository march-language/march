# `--reflect-parity` reported a false mismatch for a divisor near the largest Int

**Fixed:** 2026-12-25

## What was wrong

`--reflect-parity` evaluates a reflected function's logic definition on ground
inputs and compares the result with the interpreter. Its evaluator
(`lib/refinecheck/reflect_parity.ml`, `euclid`) computed the SMT-LIB remainder as
`((x mod |k|) + |k|) mod |k|`. The inner add was not range-checked. With the
largest Int as the divisor, `1 + max_int` wrapped to the smallest Int and the
remainder came out as -1.

So the tool printed `MISMATCH` and `parity: RED (... this is a compiler bug)` for
a correct definition. `Random.span_pick` (`lo + int_mod(raw, hi - lo + 1)`) showed
it at `(1, 1, max_int)`: "the interpreter returns 2, the logic 0".

The logic itself was right. `Refine_scope.truncating_division` encodes March's
truncating `/` and `%` over the unbounded SMT Int, and z3 never saw the wrap.

## The fix

`euclid` now takes OCaml's truncating quotient and remainder and adjusts by one
step when the remainder is negative. No intermediate leaves the 63-bit range.
`x - r` at the smallest Int, the other unchecked step in the old code, is gone
too. The two cases the evaluator cannot hold are still `Logic_overflow`: a
divisor equal to the smallest Int, and the smallest Int divided by -1.

## Test

`reflect-parity`, "division and remainder by a divisor near the largest Int
agree": `int_mod`, `int_div`, `%` and `/` with a negative divisor, and the
floor forms, each with a refined divisor so the boundary inputs reach the
largest Int. Before the fix three of the four rows were `MISMATCH`.

Found by the partial-function reflection work, which ran the parity net over
`stdlib/random.march`.
