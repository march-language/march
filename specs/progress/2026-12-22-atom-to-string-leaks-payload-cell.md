# `[P3]` Compiled `to_string` of a payload atom leaks its cell (2026-12-22)

Found while auditing builtins for
`specs/progress/2026-12-19-escape-never-retains-builtin-list.md`.

```march
mod Lk do
  needs IO.Console
  pfn mk(n : Int) : Atom do if n > 0 do :pay(n) else :none end end
  pfn go(i : Int, acc : Int) : Int do
    if i == 0 do acc else go(i - 1, acc + string_length(to_string(mk(i)))) end
  end
  fn main() needs IO.Console do println(to_string(go(5, 0))) end
end
```

Built with `--rc-trace` and run with `MARCH_TRACE_GC=1`, `scripts/gc-trace-report.py` lists
five live 40-byte cells allocated in `go`, one per `to_string` (or `println`) of a fresh
payload atom.

`atom_to_string`, the builtin behind `Show$Atom.show`, has no row in
`Borrow.extern_borrow_table` (`lib/tir/borrow.ml`), so its argument is passed as owned, but
the generated `@march_atom_to_string` only reads it and nothing releases it.

Fix: add `("atom_to_string", [true])`, with a leak probe over a payload atom, and check that
a nullary atom's (odd) word reaches only refcount entry points that skip it. Then
`atom_to_string` can also go into `Escape.never_kept_args`.

## Fixed (2026-12-22)

`Borrow.extern_borrow_table` has a row for `atom_to_string`, so the caller keeps the atom and
releases it. A nullary atom's word is odd, which every refcount entry point and its inlined
form (`Llvm_rc_inline`) skip. `atom_to_string` is also in `Escape.never_kept_args` now.

Test: the `to_string(Atom)` leg of `test/native/builtin_borrow_leak_probe.march` (10,000
payload atoms with a String field, 1 in 3 nullary, beside one atom shown on every iteration and
read at the end). It leaked before; now flat at `--opt 0` and `--opt 2`, and clean under
valgrind with `MARCH_MALLOC=libc`.
