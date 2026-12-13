`[P3]` A module-level `let` whose right-hand side names a sibling in the same module fails

Found while fixing the function-typed module-level `let`
(`specs/progress/2026-11-07-function-typed-module-let-outside-entry.md`). Both cases are in a
non-entry module and both are front-end/interpreter problems, not lowering ones; native builds of
the first case are right.

1. A sibling `fn`: the checker accepts it, native prints `11`, the interpreter fails with
   `unbound variable: Cst.make`.

   ```march
   mod M2 do
     needs IO.Console
     mod Cst do
       fn make(n : Int) : Int do n + 1 end
       let k = make(10)
     end
     fn main(_c : Cap(IO.Console)) : () do
       println(int_to_string(Cst.k))
     end
   end
   ```

2. A sibling `let`: `march --check` rejects it with a misleading
   ``Unknown module `Cst`. Did you mean `Csv`?`` [unknown_qualified_name] pointing at each bare
   sibling name.

   ```march
   mod Cst do
     let inc = fn x -> x + 1
     let compose = fn (f, g) -> fn x -> f(g(x))
     let inc2 = compose(inc, inc)
   end
   ```

Workaround: put the helper in another module (`let add10 = Mk.make_adder(10)`), as
`test/native/module_let_fn.march` does.

## Fixed (2026-12-13)

1. **Sibling `fn`, interpreter.** The `let` body names `Cst.make`. A module's qualified
   names are registered (`module_registry`) only when its body finishes, so the lookup
   failed. `Eval.lookup` now has a last fallback: a qualified name whose prefix is the
   module being initialised (any suffix of `module_stack`) is looked up bare in the current
   env. It runs only after every registry lookup misses, so it only changes behaviour during
   a module's own initialisation. One message changed: a nested `let` that calls a fn
   declared AFTER it now fails with "stub later called before initialisation", the same as
   at the top level, instead of "unbound variable: Outer.later" (`test/test_eval.ml`,
   "let calling a later fn still fails", updated).
2. **Sibling `let`, type checker.** `Cst.inc` from inside `Cst` hit the misspelled-module
   check (`unknown_single_qualifier`): `Cst` is not in `local_mods` while its own body is
   checked, and no `Cst.`-prefixed binding exists yet. The check now exempts the module
   being checked (`env.current_module`, or its last component). A misspelled module
   (`Lsit.length`) is still reported.

Tests: `test/test_eval.ml`, group "eval": "module let calls a sibling fn" and "module let
uses sibling lets" (each type-checks and evaluates). Checked by hand: native and interpreted
agree (11 and 3), and a top-level `mod Cst` with sibling lets runs.
