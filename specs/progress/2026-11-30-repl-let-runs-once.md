# REPL JIT: a `let`'s right-hand side runs once

**Logged:** 2026-11-30 · **Status:** done

## Problem

Under the REPL JIT, a simple `let` (a `PatVar` binding) was compiled and run by
`Repl_jit.run_decl`, then evaluated again by the interpreter
(`Eval.eval_prompt_decl`) because the interpreter env was "the source of truth for
value display". Any effect in the right-hand side happened twice:
`let x = println("a")` printed `a` twice, and in a Scroll notebook every control
built in a `let` (`let m = ScrollInput.select(...)`) was shown twice. The TUI hid
the duplicate print with `capture_stdout`, but not other effects (a file write, a
Vault update, a message send).

## Change

`lib/repl/repl.ml`, line REPL and TUI: the interpreter evaluates the binding only
when `run_decl` raises `Failure` (the JIT could not compile it). When the JIT bound
it, the displayed value comes from `jit_binding_text`, which compiles the bare name
as an expression (`run_expr`) and so reads the binding's slot rather than re-running
its right-hand side; Scroll mode displays nothing and skips even that.

A JIT-compiled `let` is therefore no longer in the interpreter env, as JIT-compiled
`fn`s already were not; the paths that use the interpreter under the JIT (a tuple-
pattern `let`, `let?`) already could not see JIT bindings, and vice versa.

Tests (`test/test_jit.ml`, `repl_session`): `let r = println("ran-the-let")` prints
once on the clang JIT, the ORC JIT and the interpreter, and the next binding's value
still displays.
