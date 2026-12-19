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
