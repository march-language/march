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

## Fixed (2026-12-20)

`let g : Int -> String = Show.show` and a bare `show` passed where the
expected type is concrete were already resolved (Mono's
`resolve_iface_value`). The failing case was the generalized binding
`let f = show`, typed `('a) -> String`: no call names `show`, and the
binding's own type gives Mono nothing to dispatch on.

Mono (`rewrite_calls`, `lib/tir/mono.ml`) now treats
`let f = <interface method>` with a generic `f` as an alias: every free use
of `f` in its scope is renamed back to the method (`rename_free`, which stops
at a rebinding), and the binding disappears. A call `f(x)` then dispatches
on `x` like a direct `show(x)`. Two more pieces were needed:

- A literal first argument dispatched as Unit in both the EApp and the
  ECallPtr interface arms (`| _ -> Tir.TUnit`), so `f(3)` printed `()`. It
  now takes the literal's type (`atom_ty`).
- `List.map(xs, f)`: the renamed `show` atom still has the generic type.
  When a call is specialised, an argument whose type has type variables
  and whose specialised parameter type has none is resolved again against
  that parameter type, so the method becomes `Show$Int.show`.

Checked compiled, interpreted, `--jit` and `--target js` (JS printed `()`
for `f(3)` before; same cause).

Test: `test/native/iface_method_as_value.march` (calls at a literal, a
variable, a user type, `Show.show` unannotated and annotated, `f` passed to
`List.map` at two types, and a later local named `show`).

Not covered: `let f = show` used at a type with no `Show` impl. The checker
accepts it through the generic binding (a direct `show(Meters(1))` is
`missing_impl`), the interpreter prints it structurally, and compiled it
still fails to link when passed as a value.
