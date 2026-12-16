# `[P3]` JIT REPL: an interface method of a loaded file's impl is an unknown callee (2026-12-14)

Found while fixing `2026-11-23-repl-preload-lib-interface-impl` (now in `specs/progress/`).
In the JIT REPL (`march repl FILE`, without `MARCH_REPL_INTERP=1`), calling an interface
method whose impl FILE declares fails to compile, even when the interface is in the same file:

```march
mod Same do
  needs IO.Console
  interface Hi(a) do
    fn hi : a -> String do
      fn _x -> "default hi"
    end
  end
  type Mine = Mine(Int)
  impl Hi(Mine) do
  end
  fn main() do println(hi(Mine(1))) end
end
```

    march(1)> hi(Mine(1))
    error: March_tir.Llvm_calls.Unknown_callee("`hi` (called from `$clodrop$$Clo_$jp7__repl2_method_words$0_Authority_method_words`) is not a function in scope and not a runtime builtin")

An impl that writes the method itself (no default) fails the same way. The interpreter REPL
(`MARCH_REPL_INTERP=1`), `march FILE`, `--jit`, `--compile` and `--target js` all print
`default hi`. Likely cause: `load_decls_list` registers a loaded file's `DFn`s and `DMod`s
with the JIT (`jit_register_fn`, `Repl_jit.register_module_decl`) but not its `DImpl`s, so
the dispatch name `hi` has no JIT definition.
