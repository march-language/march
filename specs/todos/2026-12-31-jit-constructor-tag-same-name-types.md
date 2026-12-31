# `--jit` mixes up constructors when two modules declare a type of the same name, or by a qualified pattern

**Logged:** 2026-12-31. Present on main before `entry_module_reference`; the interpreter, native code and
JavaScript are right.

1. A constructor built in a nested module and matched in the entry prints an address (47007925408256), not 7:

```march
mod App do
  needs IO.Console
  type Colour = Red | Shade(Int)
  mod Inner do
    fn paint(n : Int) : App.Colour do App.Shade(n) end
  end
  fn main() needs IO.Console do
    match Inner.paint(7) do
      Red -> Authority.must(println("red"))
      Shade(n) -> Authority.must(println(int_to_string(n)))
    end
  end
end
```

2. With `type Colour = Red | Blue` in a library `Own` and `type Colour = Red | Shade(Int)` in the entry,
   `Own.code(Blue)` called from a third module that has `import Own` takes the `Red` arm.

Found while writing `test/entry_module`, whose fixtures avoid both.
