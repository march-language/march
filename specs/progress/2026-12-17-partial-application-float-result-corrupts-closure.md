# `[P1]` A curried callback with a Float result computes garbage when compiled (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Compiled only: the interpreter and JS are right.

```march
Enum.fold([1.5, 2.5, 10.0], 0.0, fn acc -> fn x -> acc +. x)   -- 14.    compiled: 10.
Enum.reduce([1.5, 2.5, 10.0], fn a -> fn b -> a +. b)          -- Some(14.)  compiled: Some(10.)
Enum.fold([1, 2, 3], 0.5, fn acc -> fn x -> acc *. 2.0)        -- 4.     compiled: 0.
```

`Hamt.fold` with a Float accumulator is wrong too. A user function of the same shape
(`f : b -> a -> b`, called as `let g = f(acc)` then `g(x)`) also fails when the callback is called
from a local fn inside it (as `Enum.fold`'s `go` does), so this is not limited to the stdlib; the
same calls made directly in a top-level fn are right (see Fixed below). Int accumulators in an Int-returning fold are fine.

Cause: `convert_ty` (`lib/tir/lower_types.ml`) flattens `b -> a -> b` to a two-argument `TFn`.
`emit_callptr_closure` (`lib/tir/llvm_emit_call.ml`) has no case for FEWER arguments than
parameters: its result type falls through to the enclosing function's return type, here `Float`.
The emitted IR passes the closure returned by `f(acc)` to `march_unbox_float`, releases it, and
re-boxes the bits as the callee of the next call.

## Fixed (2026-12-17)

`emit_callptr_closure` has an arm right after the exact-arity one: a `TFn(ps, ret)` callee given
`n` arguments, `1 <= n < |ps|`, returns `TFn(ps without its first n, ret)`. The result is a
closure (`ptr`) and never reaches the `ctx.ret_ty` fallback. `lower_types.ml` is unchanged.

The cause was wider than Float callbacks. The fallback read the ENCLOSING function's return type, so
an Int callback partially applied inside a Float-returning function was broken too
(`int_in_float_local`: `45592743.5` for `42.5`). It is visible only where the callee's type comes
from inference, i.e. flattened: a callback captured by a local `fn go` (`Enum.fold`, `Enum.reduce`,
`hamt_fold`). A top-level fn's annotated param keeps the curried `TFn([b], TFn([a], b))` shape from
`lower_ty`, which already took the exact-arity arm, so `myfold` with no local fn was right.

Verified:
- `test/native/curried_float_callback.march` (compiled, interpreted, `--target js`, one
  `.expected`): before the fix, the compiled rows `enum_fold`, `enum_reduce`,
  `enum_fold_int_elem`, `hamt_fold`, `myfold_local_float` and `int_in_float_local` were wrong;
  after it, all three backends match.
- `MARCH_SANITIZE=1` build of the fixture: runs clean, output matches.
- `--rc-trace` on `Enum.fold` over 1,000 and 10,000 Floats: one object live at exit in both, the
  same one an Int-accumulator fold leaves (allocated in `main`), so nothing per element.
  1,000,000 Floats untraced: correct sum, 68 MB max RSS (about the size of the list).
- `scripts/oracle-base.sh --base e1fad7b9c ir`: only the new fixture plus `native_gpu_cpu`.
  The latter embeds the absolute path of the compiler's `stdlib/gpu.march` in an assert message,
  and the base compiler lives under `~/.cache/march-oracle-base/`. With one compiler location, the
  HEAD and fixed compilers emit byte-identical IR for it. No existing fixture's IR moved.
