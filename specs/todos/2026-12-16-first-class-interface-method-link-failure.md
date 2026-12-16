# `[P3]` Compiled: a built-in interface method used as a value fails to link (2026-12-16)

Split out of `specs/progress/2026-12-16-derived-impl-bare-builtin-calls-capturable.md`, where
it was seen on 2026-11-11 and not investigated. Re-run on 2026-12-16:

```march
mod Main do
  needs IO.Console
  fn main() needs IO.Console do
    let f = show
    println(f(3))
    let g : Int -> String = Show.show
    println(g(4))
  end
end
```

The interpreter prints `3` and `4`. `march --compile` stops at clang:
`error: use of undefined value '@show'` (the closure trampoline calls a bare `@show`).

A call `show(x)` is resolved by Mono from the argument's type; a bare reference has no call
for Mono to resolve, so the name reaches the emitter as if it were a top-level function.
Likely fix: lowering eta-expands a reference to an interface method that is not in call
position (`fn x -> show(x)`), giving the lambda's parameters the instantiated type the
typechecker recorded for the reference, so the call inside dispatches as usual. The parameter
types are the part that is not trivial: without them the inner call has nothing to dispatch on.
