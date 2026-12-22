# Compiled `impl Show` calling a nested `to_string` loops forever

**Fixed (2026-12-22).** An impl body in a module was lowered with only that module's own bare
names qualified (`Lower.collect_iface_impls`, Pass 1). `CallFailure.to_string(e)`, a fn of a
module nested beside the impl, stayed as written and named no fn; mono took it for the generic
`to_string`, which calls the impl's `show`. The same body shape in an entry module worked
because its nested modules need no prefix. Impl bodies now use the scopes ordinary module fns
use (`Lower_decls.rename_scoped_vars`): the module's fns, its submodules' fns, and every
enclosing module's. The last also fixes an impl calling a fn of the module around it, which did
not compile. `stdlib/actor.march`'s `show` calls `CallFailure.to_string` again.

Test: `test/native/impl_calls_nested_module_fn.march`, compiled, interpreted and on the JS
target; also checked under `--jit`.

---

`[P3]` In `stdlib/actor.march`, beside `type CallFailure`:

```march
mod CallFailure do
  fn to_string(e : CallFailure) : String do
    match e do
      CallTimeout -> "no reply (timeout or unhandled Call)"
      ...
    end
  end
end

impl Show(CallFailure) do
  fn show(e : CallFailure) : String do
    CallFailure.to_string(e)
  end
end
```

A program that prints one compiled never returns (it spins; the interpreter prints
`abandoned: busy`):

```march
mod Main do
  needs IO.Console
  fn main() needs IO.Console do
    println(to_string(Actor.Abandoned("busy")))
  end
end
```

`march --compile -o t t.march && ./t` hangs. The same shape in a user module (`type
Color`, `mod Color do fn to_string ... end`, `impl Show(Color)` calling
`Color.to_string(c)`) works compiled, so it looks specific to a stdlib module, likely
`CallFailure.to_string` inside the impl resolving to the generic `to_string`, which calls
`show` again. `stdlib/actor.march` repeats the match in `show` instead; restore the call
there once this is fixed.
