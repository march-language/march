# `[P3]` JIT REPL: an impl in a `:load`ed module that the module never calls is not compiled (2026-12-20)

Found while fixing `specs/progress/2026-12-16-jit-repl-impl-in-module-or-at-prompt.md`.

```march
mod Same do
  needs IO.Console
  interface Hi(a) do
    fn hi : a -> String do
      fn _x -> "default hi"
    end
  end
  type Mine = Mine(Int)
  type Yours = Yours(Int)
  impl Hi(Mine) do
    fn hi(_m) do "mine" end
  end
  impl Hi(Yours) do
    fn hi(_y) do "yours" end
  end
  fn main() do println(hi(Mine(1))) end
end
```

    march(1)> :load same.march
    march(2)> Same.hi(Same.Mine(2))
    = "mine"
    march(3)> Same.hi(Same.Yours(1))
    error: March_tir.Llvm_calls.Ambiguous_iface_call("ambiguous interface-method call to `Hi$Yours.hi`: 2 implementations are in scope ...")

The same for an impl that inherits the interface's default method.

Cause (by reading): the module's registration compiles what Mono reaches. An impl
method whose parameter is unannotated lowers with a type variable, so Mono does
not seed it and emits only the specialisations the module's own code calls. A
later fragment does not lower a module-nested context impl's body
(`collect_iface_impls`, `lib/tir/lower.ml`: top-level impls only, because a
module-nested body names module-local helpers that path does not lower), so
nothing ever compiles `Hi$Yours.hi`.

Fix direction: at registration, specialise each impl method of the module at
its impl's head type (the first parameter is the impl type for these), or let a
fragment lower a module-nested context impl with the module's helpers
qualified, as Pass 2 does. Test: the session above in `test/test_jit.ml`.

## Fixed (2026-12-22)

`collect_iface_impls` now lowers the body of any context impl that is not the stdlib's, not
only a top-level one. The reason given for leaving nested ones out no longer held: the
generic stdlib impls already go through the path that qualifies a body's calls to its
module's own functions, and those functions are compiled with the module. The fragment that
makes the call compiles the specialisation; later calls reuse it. An inherited default
method and a generic impl (`impl Hi(Box(a)) when Hi(a)`) work the same way.

Test: `test/test_jit.ml` "an impl a :load-ed module never calls (JIT)".
