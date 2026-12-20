# `[P3]` JIT REPL: an impl inside a loaded module, or typed at the prompt, is not used (2026-12-16)

Found while fixing `specs/progress/2026-12-16-jit-repl-loaded-interface-method-unknown-callee.md`
(the preload case, `march repl FILE`, which loads the file's declarations flat). Two
neighbours are still wrong in the JIT REPL; the interpreter REPL (`MARCH_REPL_INTERP=1`) is
right in both.

1. **`:load FILE`** wraps the file in a `mod`. With the `Same` module of the fixed todo:

       march(1)> :load same.march
       march(2)> Same.hi(Same.Mine(1))
       error: March_tir.Llvm_calls.Ambiguous_iface_call("ambiguous interface-method call to `Hi$Mine.hi`: 1 implementations are in scope ...")

   The impl is in the lowering context, but `collect_iface_impls` (`lib/tir/lower.ml`) lowers
   a context impl's body only at the top level (`mod_prefix = ""`): a module-nested body
   names module-local helpers that are not lowered into a fragment by that path.

2. **An impl typed at the prompt is ignored.** After `type Mine = Mine(Int)` and
   `impl Show(Mine) do fn show(m) do "MINE" end end`, `show(Mine(2))` prints `= "Mine(2)"`
   (the structural fallback), not `"MINE"`. The prompt path (`lib/repl/repl.ml`, the
   `| _ ->` arm after the `DFn` / `DLet` cases) evaluates a `DImpl` in the interpreter only
   and never tells the JIT. Seen, not investigated further; calling
   `Repl_jit.register_module_decl` there, as the preload now does, is the likely fix.

## Fixed (2026-12-20)

1. **`:load FILE`.** `Repl_jit.register_module_decl` appended the module to
   the session's lowering context BEFORE lowering it, so `collect_iface_impls`
   met its impl first as context (module-nested: registered, body not
   lowered) and then skipped it as already registered when the module itself
   came by. `Hi$Mine.hi` was never compiled, and the module's own `main` and
   every prompt call were ambiguous interface calls. The module is now
   lowered with the context from before it and appended after.
2. **An impl typed at the prompt.** `jit_register_mod` (`lib/repl/repl.ml`),
   which the prompt path calls for a declaration, now hands a `DInterface`
   or `DImpl` to `Repl_jit.register_module_decl`, as the preload does.

Tests in `test/test_jit.ml`: "an impl typed at the prompt (JIT)" and "an
impl in a :load-ed module (JIT)" (`Same.hi(Same.Mine(2))` and `Same.main()`).

Still open, filed as
`specs/todos/2026-12-20-jit-repl-loaded-module-impl-uncalled.md`: an impl in
a `:load`ed module that nothing in the module calls is not compiled.
