# `[P3]` Closure call: a partial application in the middle of a mixed TFn chain may take the enclosing fn's return type (2026-12-18)

Found by the final review of the 2026-12-17 stdlib-fuzz fix PR (partial application of a curried
callback). Not reproduced.

`emit_callptr_closure` (`lib/tir/llvm_emit_call.ml`, the `uncurry_ret` fallback around lines
757-767) handles a callee typed with exactly as many parameters as arguments, fewer arguments than
a flat `TFn(ps, ret)` (the 2026-12-17 arm), and a chain of single-parameter `TFn`s. A MIXED chain
given a count that ends inside a multi-parameter link, e.g. `TFn([a], TFn([b; c], R))` called with
2 arguments, makes `uncurry_ret` answer `TVar "_"`, and the following fallback then substitutes
`ctx.ret_ty`, the enclosing function's return type: exactly the 2026-12-17 bug's mechanism. The fix
is the same arm one level down: when `n < List.length ps` in a link, return
`TFn(ps without its first n, ret)`.

Reaching it from source, tried 2026-12-18, not reached. A function `mk(n : Int) : Float -> String
-> Float` (a curried result) passed as `f : Int -> Float -> String -> Float` to a function whose
local `go` calls `f(k, 0.5)` is rejected by the typechecker: "`mk` takes 1 argument, but
`two_then_one` calls its parameter `f` with 2 arguments" [callback_arity_mismatch]. Calling
`mk(m)(0.5)` is a parse error ("`f(...)(...)` is not a chained call"), and splitting it as
`let g = mk(m)` then `g(0.5)` gives a single-parameter link each time, which the existing arms
handle. So no source program found produces the mixed chain; it may be unreachable. Keep the fix
small if it is ever done (the one arm above), or close this once a lowering invariant rules the
shape out.

## Fixed (2026-12-20), pinned on hand-built TIR

Tried again to reach it from source: a record field and a constructor field
typed `Int -> r` with `r := Float -> String -> Float`, called with 2
arguments (`b.f(2, 0.5)`, `Wrap(f) -> f(3, 0.25)`). Both reach
`emit_callptr_closure` with the FLAT type `(Int, Float, String) -> Float`
(the typechecker's view through `convert_ty`), which the 2026-12-17 arm
already handles; the mixed chain shows up only on the erased default branch
(`(Int) -> 'r`), which no call reaches. `lower_ty` makes single-parameter
links and `convert_ty` one flat link, so no source program was found that
produces the shape.

The arm is added anyway (`lib/tir/llvm_emit_call.ml`, `uncurry_ret`): when
the count ends inside a multi-parameter link, the result is
`TFn(that link's remaining params, ret)`, as the flat arm does one level up.

Test: "closure call ending inside a mixed TFn chain link" in
`test/test_codegen.ml` (group `llvm_emit correctness`) emits a fn taking
`f : TFn([Int], TFn([Float; String], Float))` that calls `f(k, 0.5)` and then
the result with `"abc"`, inside a Float-returning fn, and counts
`march_unbox_float` calls: 2 without the arm (the closure was unboxed as a
Float), 1 with it.
