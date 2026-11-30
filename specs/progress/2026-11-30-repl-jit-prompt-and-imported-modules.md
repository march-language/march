# REPL JIT: modules typed at the prompt or imported are callable

**Logged:** 2026-11-30 · **Status:** done

## Problem

Under the REPL JIT (both the clang and ORC backends), calling a function of a
module from a later input failed when the module was typed at the prompt or
pulled in by `import`:

```
march> mod M do fn f(x: Int): Int do x + 1 end end
march> M.f(1)
error: March_tir.Llvm_calls.Unknown_callee("`M.f` (...) is not a function in scope ...")
```

`MARCH_REPL_INTERP=1` printed 2. Scroll notebooks define a helper module in one
cell and use it in the next, so Scroll had to default to the interpreter.

Two causes:

1. **The module was never compiled.** A compiled fragment only `declare`s
   functions an earlier fragment compiled (`Llvm_ctx.repl_prior_fns`). Only
   the `:load`/preload path called `Repl_jit.register_module_decl`; a `mod`
   typed at the prompt and the modules `import` auto-loads were evaluated by
   the interpreter alone.
2. **A module fn named like an interface method ran the method.** With the
   module compiled, `Chart.show(c)` was still lowered to `Show$Chart.show`
   (lower-time `resolve_iface_method`, and again in `Mono.rewrite_calls`'s
   prefix-stripping fallback). The native pipeline avoids this by renaming an
   entry module's interface-named fns (`Lower_state._builtin_shadows`); the
   REPL lowers with `~shadow_builtins:false`, so nothing protected the call.

## Change

- `lib/repl/repl.ml`: `jit_register_mod` compiles a module into the JIT dylib;
  called for a `mod` typed at the prompt and for each module `import` loads,
  in both the line REPL and the TUI, with the type env from before the
  declaration (as the `:load` path does).
- `lib/tir/lower_expr.ml` and `lib/tir/mono.ml`: a call whose callee is a
  function an earlier REPL fragment compiled (`Llvm_ctx.is_repl_prior_fn`) is a
  direct call, never an interface-method dispatch. Outside a JIT emit
  `repl_prior_fns` is `None`, so compiled programs are unchanged (ir-oracle).

Tests (`test/test_jit.ml`, `repl_session`): a typed module with `inc` and `show`
on the clang JIT, the ORC JIT and the interpreter, and the same module found on
`MARCH_LIB_PATH` by `import` (clang JIT). Both JIT cases fail without the fix.

## Not fixed

A top-level `let` whose value has a side effect still runs twice under the JIT:
once compiled (`run_decl`) and once in the interpreter, which keeps the value
for display (`let x = println("a")` prints twice). Logged as a todo.
