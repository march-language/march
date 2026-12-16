# The interpreter frames a non-entry `main` like compiled code does

From `specs/todos/2026-11-15-ocap-p4-frame-follow-ups.md` (the other items stay open there,
including frames for interface impl methods and REPL-shell fns, which were not started).

`Eval.framed_call` skipped the run-time frame of every fn named `main`, on the grounds that
`main`'s `needs` clause is the launch request. That is true only of the entry `main`. Compiled
code skips only the entry (`Tir_names.entry_main_of_names`), so a scoped clause on another
module's `main` was enforced compiled and ignored interpreted:

```march
mod Main do
  needs IO.Console, IO.FileRead
  mod Lib do
    needs IO.Console, IO.FileRead
    fn main(p : String) : String needs IO.FileRead("/srv/") do
      match File.read(p) do Ok(_) -> "read" Err(_) -> "refused" end
    end
  end
  fn main() do println(Lib.main("/etc/hostname")) end
end
```

printed `read` interpreted and `refused` compiled. `eval_module_env` now records the entry's
qualified name (`Cap_request.entry_main`, the AST twin of the compiled rule) in
`Eval.entry_main_name`, and `framed_call` skips the frame only for that fn. Outside a program
run (the REPL, a unit test) the entry is a bare `main`, as before.

Test: `non-entry main is framed` in `test/test_eval.ml` (returned `ok` under the old rule).
The entry `main`, top-level or nested, is still refused "by the launch grant", not by a frame
(checked by hand on both shapes).
