# The REPL cannot call a function of a module declared at the prompt

Found 2026-11-10 (ocap phase 3 probes). In `march repl`:

```
march(1)> mod Dep do
  needs IO.Console
  fn slurp(p : String) : String do
    match File.read(p) do
      Ok(s) -> s
      Err(_) -> "none"
    end
  end
end
march(2)> Dep.slurp("/nonexistent")
error: March_tir.Llvm_calls.Unknown_callee("`Dep.slurp` is not a function in scope and not a runtime builtin")
```

The declaration is accepted; the call fails in the JIT's fragment compilation.

## Closed 2026-12-16: already fixed

Re-run on main at `e591fe34`: the declaration is accepted and the call answers. The repro
above no longer typechecks as written, for unrelated reasons (`File.read` now returns
`Result(Result(String, FileError), Refusal)` and the module needs `IO.FileRead`); with
`needs IO.FileRead` and an `Ok(Ok(s)) -> s` arm, `Dep.slurp("/nonexistent")` prints
`= "none"` under the JIT. The fix was the prompt-module registration of 2026-11-30
(`specs/progress/2026-11-30-repl-jit-prompt-and-imported-modules.md`).

Pinned by "prompt module with needs and a capability call (clang JIT)" in `test/test_jit.ml`.
