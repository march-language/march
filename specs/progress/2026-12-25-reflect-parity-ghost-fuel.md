# `--reflect-parity` failed on a ghost model that is slow at the largest Int

**Fixed:** 2026-12-25

## What was wrong

`--reflect-parity` runs each reflected function in the interpreter on generated
inputs, including the largest `Int`. A `ghost fn` that recurses once per unit of
its argument, such as `Decimal.ten_pow_dec`

```march
ghost fn ten_pow_dec(n : Int) : Int do
  if n <= 0 do 1 else 10 * ten_pow_dec(n - 1) end
end
```

runs out of interpreter fuel there. The net counted that as
`INTERPRETER-FAILURE` and printed `parity: RED`. `stdlib/decimal.march` had three
such rows (`ten_pow_dec`, `scaled_to_dec`, `pow_model_dec`).

Nothing was wrong with the definitions. A ghost function is erased before the
program runs, so how long it would take to run is not a property anyone relies
on. Its termination is proved by the termination checker, which is what admits
it to the logic in the first place.

## The fix

- `Reflect_state.ghost_syms` records the logic symbols of `ghost fn`s
  (`Refine_reflect`, where the symbol's origin is recorded).
- In `Reflect_parity.check_fn`, the fuel running out in a ghost function is
  "not compared" for that input. Other inputs are still compared, and a panic,
  a match failure or a wrong value in a ghost function is still RED.
- The fuel running out in a function the program runs is still RED.

## What this gives up

For a ghost function the net no longer treats "did not finish" as a sign that a
non-terminating function was admitted. The termination checker remains the
guard for that.

## Test

`reflect-parity`, "a ghost function that runs out of fuel is not-compared; a
program function is still RED": the same recursion as a `ghost fn` (row
`agree`) and as a plain `fn` (row `INTERPRETER-FAILURE`, "runs out of fuel").

`--reflect-parity stdlib/decimal.march` now has 0 interpreter failures and 0
mismatches.
