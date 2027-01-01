Parameter annotations were ignored in a function with several heads or a value guard

```march
fn wr(Nil, y : Int) : Int do 1 end
fn wr(Cons(x, r), y : Int) : Int do 2 end
fn g(x : Int, n : Int) : Int when n > 0 do 1 end

wr([], "s")      -- typechecked
g("x", 1)        -- typechecked
```

`desugar_fn_def` merges the heads into one clause. Unless the first head matches every call, it gave the
merged parameters no type, so that one head's refinement would not become the contract of the others.
The base type went with the refinement. So did a bound in brackets (`fn multi[a : Eq](Nil, y : a)`): its
`a` was a variable that no parameter used.

- `merged_param_ty` (`lib/desugar/desugar.ml`) gives the parameter the first head's annotation with the
  refinements removed (`base_ty`).
- An annotation of another head that reads differently is checked on the argument, as
  `(arg : T)`. The typechecker decides, because `T` and `Mod.T` can be one type. Letters of type
  variables may differ between heads.
- A linear type and a capture set (`needs`) still give no type: they hold for one head only.
- Messages no longer name the generated `__arg1`.

Left open: `specs/todos/2027-01-01-bracketed-bound-on-a-later-head.md`.

Tests: `test/errors/type_mismatch_*` (heads that disagree, and a wrong argument) and
"annotations of a function with several heads" in `test/test_compiler.ml`.
