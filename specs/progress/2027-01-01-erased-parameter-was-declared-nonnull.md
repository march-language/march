# Compiled with `--opt 2`: a `None` in a parameter of erased type crashed

`[P1]` 2027-01-01. Found while moving `forge deploy --plan` to March: `forge-march` read through a null pointer on one random
input in the first few dozen.

```march
let row = fn (change, old_fp, new_fp) -> { title: p.name, old_fp: old_fp, new_fp: new_fp, change: change }
row(change_of(p.before, p.after), fp(p.before), fp(p.after))
```

After monomorphisation the lambda's parameters still have a type variable (`old_fp : '_108388`). Their values are
`Option(String)`, whose `None` is the null pointer. `Llvm_ctx.llvm_param_ty` gave every `TVar` parameter
`ptr nonnull dereferenceable(16)`. The exception for such options goes by the type's name, and a variable has none. LLVM inlined
`row` and `fp`, saw the result go into a `nonnull` parameter, and dropped the test for `None` in `fp`: the next load read the
record at address 0.

A variable can also stand for an integer, which is passed as a tagged pointer, so `dereferenceable(16)` was wrong too. Such a
parameter is now a plain `ptr`.

A dev build (`-O0`) was right. `--verify-tir` and `--bisect-pass` could not see it: the TIR is correct, and the bisection builds
with the dev settings even when `--opt 2` is given (`specs/todos/2027-01-01-bisect-pass-ignores-opt.md`).

Test: `test_erased_parameter_holds_none` in `test/test_codegen.ml`, in a dev build and with `--opt 2`. It crashes in the second
with the old compiler.
