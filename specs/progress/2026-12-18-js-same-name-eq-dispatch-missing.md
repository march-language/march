# `[P3]` `--target js`: `==` on two same-short-name types with hand-written `Eq` fails to build (2026-12-18)

Filed from the final review of the 2026-12-17 stdlib-fuzz PR 2 (compiled `==` dispatch).

Two distinct types with the same short name in different modules, each with a
hand-written `impl Eq`, compile and run correctly natively (`NA` → true, `NB` → false
below), but `--target js` now fails with

```
builtin __march_ifdispatch$Eq$eq$Thing has no JavaScript-target implementation
```

Before PR 2, JS compared them structurally (a wrong answer for `NA`). It is a clear
compile error, not a wrong answer, and general user interfaces already have the same
JS limitation for same-short-name dispatch.

Repro (reviewer scratch `e.march`):

```march
mod Top do
  needs IO.Console
  mod NA do
    type Thing = TA(Int)
    impl Eq(Thing) do
      fn eq(x, y) do true end
    end
    fn mk(n) do TA(n) end
  end
  mod NB do
    type Thing = TB(Int)
    impl Eq(Thing) do
      fn eq(x, y) do
        match (x, y) do (TB(a), TB(b)) -> a == b end
      end
    end
    fn mk(n) do TB(n) end
  end
  fn main() do
    println("NA 1 vs 2 (impl says true): " ++ to_string(NA.mk(1) == NA.mk(2)))
    println("NB 1 vs 2 (impl says false): " ++ to_string(NB.mk(1) == NB.mk(2)))
    println("NA list: " ++ to_string([NA.mk(1)] == [NA.mk(2)]))
    println("NB list: " ++ to_string([NB.mk(1)] == [NB.mk(2)]))
  end
end
```

**Cause:** when the short name is ambiguous, `Mono`/`Lower` route the call through the
ctor-tag dispatcher `__march_ifdispatch$<Iface>$<method>$<T>`, which the LLVM emitter
implements and the JS emitter does not.

**Suggested fix:** implement `__march_ifdispatch$...` in the JS backend (switch on the
constructor tag / type identity to the right impl, as `llvm_emit` does), which also fixes
same-short-name general-interface dispatch under JS. Add the program above as a JS
golden.

## Fixed (2026-12-20)

`Js_emit` now emits the `__march_ifdispatch$<Iface>$<method>$<Short>` sentinel
(`emit_iface_dispatch`). Native code switches on the value's globally unique constructor
tag (`Llvm_dispatch`); a JS value carries only its constructor's bare name in `$`, so the
call becomes `(a0.$ === "TA" || ...) ? impl_A(args) : impl_B(args)`, one test per
constructor of each declaring type (from `Dispatch_registry`'s rows and the module's type
defs). This covers `==` and any same-short-name general-interface method.

When the declaring types share a constructor name (both `type Thing = Same(Int)`), or a
row's type has no constructors, a JS value cannot say which type it is. The build then fails
with "same-named types `NA.Thing`, `NB.Thing` cannot be told apart on the JavaScript
target: they share the constructor name `Same` ...", instead of calling the wrong impl.
Native backends still dispatch that case correctly.

Tests: test/native/same_name_eq_dispatch (the repro plus a nullary constructor and `!=`,
compiled, interpreted and `--target js` against one `.expected`; JS failed to build before)
and test_codegen "--target js rejects same-name types sharing a constructor name".
