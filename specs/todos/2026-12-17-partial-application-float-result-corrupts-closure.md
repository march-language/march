# `[P1]` A curried callback with a Float result computes garbage when compiled (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Compiled only: the interpreter and JS are right.

```march
Enum.fold([1.5, 2.5, 10.0], 0.0, fn acc -> fn x -> acc +. x)   -- 14.    compiled: 10.
Enum.reduce([1.5, 2.5, 10.0], fn a -> fn b -> a +. b)          -- Some(14.)  compiled: Some(10.)
Enum.fold([1, 2, 3], 0.5, fn acc -> fn x -> acc *. 2.0)        -- 4.     compiled: 0.
```

`Hamt.fold` with a Float accumulator is wrong too. A user function of the same shape
(`f : b -> a -> b`, called as `let g = f(acc)` then `g(x)`) also fails, so this is not limited to
the stdlib. Int accumulators are fine.

Cause: `convert_ty` (`lib/tir/lower_types.ml`) flattens `b -> a -> b` to a two-argument `TFn`.
`emit_callptr_closure` (`lib/tir/llvm_emit_call.ml`) has no case for FEWER arguments than
parameters: its result type falls through to the enclosing function's return type, here `Float`.
The emitted IR passes the closure returned by `f(acc)` to `march_unbox_float`, releases it, and
re-boxes the bits as the callee of the next call.
