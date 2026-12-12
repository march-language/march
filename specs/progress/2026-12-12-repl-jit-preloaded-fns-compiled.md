# The JIT REPL compiles a preloaded file's functions

Fixed 2026-12-12. First item of specs/todos/2026-11-17-repl-jit-runs-no-conformance-fixture.md.

`march repl FILE` (the default JIT engine) preloads FILE's declarations flat through
`load_decls_list`, so the file's imports open into REPL scope. Only a `mod` among them was
registered with the JIT (`Repl_jit.register_module_decl`). A top-level `fn` went to the
interpreter alone, and the first prompt line calling one, even a one-line `twice(3)`, failed
with `Llvm_calls.Unknown_callee("`twice` ... is not a function in scope")`. The interpreter
REPL (`MARCH_REPL_INTERP=1`) was unaffected, which is why the preload tests, all
interpreter-mode, never saw it.

The fix: `Repl.jit_register_fn` compiles each preloaded top-level `fn` through
`Repl_jit.run_decl ~is_fn_decl:true`, exactly as a `fn` typed at the prompt is, with the type
environment from before the declaration. Both load paths (the line REPL's `load_decls_list`
and the TUI's `tui_load_decls_list`) do it, and both skip it once an actor has been declared,
as the prompt path does.

Test: `test/test_jit.ml` "a preloaded file's fns are callable (JIT)": a preloaded `twice`, a
`go` calling a MARCH_LIB_PATH module, and `main` are each called at the JIT prompt.

Still open in the todo: a `mod` typed at the prompt, `use Mod.*`, polymorphic prompt fns and
the JIT let path, so the cap conformance runner's `repl` mode keeps `MARCH_REPL_INTERP=1`.
