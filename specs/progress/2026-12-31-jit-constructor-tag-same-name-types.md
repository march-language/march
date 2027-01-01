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

## Fixed 2027-01-01

Three causes.

1. **`--jit` typechecked the program again with the REPL's check.** That check does not bind the entry's
   own types under the entry's name, so `App.Shade(n)` inside `App` had an error for its type.
   `checked_type_map` ignores errors in spans that name a file, so nothing was said, and the value was
   built with the boxed layout while the match read the "null or payload" one. `Repl_jit.run_program` now
   runs `check_module_full` with the stdlib's environment, the check the driver ran.
2. **A bare constructor from an import was keyed by the type's short name.** The typechecker records
   `Own.Colour` where `Red` is written; the `Tir.ty` keeps `Colour`, and the key `Colour.Red` is the
   entry's. `Lower_state.absolute_ctor_name` now reads the recorded identity, for constructions and for
   patterns. This was wrong in native builds too: `Own.code(Red)` in a module with `import Own` panicked
   with "no pattern of this `match` matched".
3. **Two new types of one name did not count as colliding under `--jit`.** The collision set is frozen to
   the prelude's. A whole program now adds its own collisions (`Collision_set.with_program`).

Limit: when the program has two types named like a *variant* of the standard library (`Tree`), the
prelude has fixed that type's layout. `march --jit` says so and runs the program interpreted. The REPL's
inputs, which are compiled one at a time, still use the frozen set alone.

Tests: `test/imports/imported_constructor` (interpreted, native, JavaScript), and "same-named types of two
modules under --jit" in `test/test_jit.ml`.
