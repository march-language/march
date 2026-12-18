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
