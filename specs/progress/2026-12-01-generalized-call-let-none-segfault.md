`[P1]` A `let` bound to a call that builds `None`s segfaulted when compiled: fixed 2026-12-01.

**Symptom.** Compiled only (the interpreter printed `2`); hit by the subway-watch app on the
v0.8.0 toolchain and still on `main`. The binary died with `SIGSEGV addr=0x8`:

```march
mod ZipNone do
  needs IO.Console

  pfn pick(a: Option(Float), b: Option(Float)): Option(Float) do
    match a do
      Some(x) -> Some(x)
      None -> b
    end
  end

  fn main(): Unit needs IO.Console do
    let maxima = List.map(List.range(0, 3), fn _ -> None)
    let row = [Some(1.0), None, Some(2.0)]
    let out = List.map(List.zip(maxima, row), fn p -> match p do (a, b) -> pick(a, b) end)
    Authority.must(println(int_to_string(List.length(List.filter(out, fn o -> Option.is_some(o))))))
  end
end
```

`List.repeat(None, 3)` and a call to a generic `pfn mk(n) do List.map(.., fn _ -> None) end`
crashed the same way. A literal `[None, None, None]` did not.

**Cause.** Block `let`s were generalized whatever their right-hand side was, so `maxima` got
the scheme `∀a. List(Option(a))`. Each use instantiated its own `a` (the zip pinned it to
`Float`), but the value the compiler lowers is the binding's, still typed
`List(Option('_61510))`. Mono specialised the map as `List.map$List_Int$Fn_Int_Option_String`,
so its `None`s used the niche (raw null) encoding, and the `Option(Float)` consumer, which is
Boxed, loaded a tag from `null + 8`. #1173 fixed the value case (`let x = None`) in lowering by
retyping the binding at its single use type, but that retyping deliberately skips calls: a
generic fn is specialised by Mono from its arguments, and here the argument types do not
mention `a`.

**Fix.** The ML value restriction, in `infer_block` (`lib/typecheck/typecheck.ml`): a block `let`
whose right-hand side is not a syntactic value (`is_syntactic_value`: literal, variable, lambda,
or a constructor, tuple, record, atom or annotation over values) and whose type is not a
function does not generalize. Its free variables are demoted to the block's level
(`demote_to_level`), not to 0, so the enclosing fn can still generalize them; the uses then
pin the one variable and Mono specialises the call at `Option(Float)`. Two shapes are exempt
and still generalize as before: function-typed results (`let f = compose(g, h)`), and a result
whose type is a bare variable, which is how a dynamic value such as `record_from_list(..)` is
typed; pinning that one made `{ built with a: 10 }` lower as a static update instead of
`march_record_update_dyn` (`erased_record_update_codegen` caught it).

A program that used one non-value `let` at two different types no longer typechecks; the
suite had none. One golden diagnostic got more precise: `test/errors/linear_generic_param_9`
now names `RingBuf(Int)` where it said `RingBuf(b)` and `RingBuf(c)`, because the task handle
`t` is no longer generalized.

Regression: `test/test_codegen.ml` `test_poly_let_call_none_compiled` (map, repeat, a generic
helper and an `if` right-hand side, at `--opt 0` and `2`).
