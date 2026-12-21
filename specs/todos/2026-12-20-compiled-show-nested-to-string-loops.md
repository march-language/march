# Compiled `impl Show` calling a nested `to_string` loops forever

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
