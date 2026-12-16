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

## Fixed 2026-12-16

Two things were missing, not one.

1. The preload (`load_one_decl` in `lib/repl/repl.ml`, both the plain and the TUI loop) now
   hands a file's `DInterface` and `DImpl` to `Repl_jit.register_module_decl`, which adds them
   to the session's lowering context. That alone turned `Unknown_callee` into
   `Ambiguous_iface_call` for `Hi$Mine.hi`.
2. An impl in the lowering context is taken as already compiled (its body is not lowered),
   which is true of the stdlib prelude only. And an impl method cannot be compiled ahead of
   its callers: it lowers with a type-variable parameter, and Mono emits it only as the
   specialisation a call site asks for. So `collect_iface_impls` (`lib/tir/lower.ml`) now
   lowers the body of a top-level context impl whose span is not in the stdlib, as it already
   did for the prelude's generic impls. The fragment that calls the method compiles the
   specialisation; later fragments find it as a prior function.

Test: "a preloaded file's interface methods are callable (JIT)" in `test/test_jit.ml` (a
default method, a written one, a Float result, a call to another fn of the file). It fails
without the fix.

Still open, filed as `specs/todos/2026-12-16-jit-repl-impl-in-module-or-at-prompt.md`: an
impl inside a module (`:load FILE`, which wraps the file in a `mod`) and an impl typed at
the prompt.
