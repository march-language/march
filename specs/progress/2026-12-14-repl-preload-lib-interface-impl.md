# The REPL's preload does not see an interface declared in a library module

Logged 2026-11-23 by the ocap phase 6 final whole-branch review, while adding
test/cap_conformance/grant_default_method.

`march repl FILE` (both modes) loads FILE's declarations, but an `impl` in FILE of an
interface declared in a `MARCH_LIB_PATH` module (`impl Greet(Mine)`, with `Greet` in
`Loudy`) is `unknown_interface`, and calls of its methods are `unbound_variable`. The same
file runs with `march FILE`, `--jit`, `--compile` and `--target js`. Functions and types of
library modules are visible to the preload; interfaces are not.

grant_default_method is listed in `repl_unsupported` (test/run_cap_conformance.ml) because of
it.

What to do: make the REPL's preload register library modules' interfaces (and their
defaults) before it checks FILE's impls, then drop the fixture from `repl_unsupported`.


## Fixed (2026-12-14)

Two gaps, both from the REPL loading declarations one at a time where the batch driver
treats the program as a whole:

1. Typechecking. `check_decl` of a library `DMod` keeps its interfaces in the module's
   inner env. The batch checker's pre-pass binds each nested module's interface under
   its bare name, with its methods (`prebind_interface_decl`). The REPL's
   `register_module_impls`, run after each loaded module and over the stdlib at start,
   now does the same, and binds a bare method name the pre-pass skips because
   `check_decl` already exported the qualified one. `prebind_interface_decl` is now in
   `typecheck.mli`.
2. Running. An impl that writes no methods gets the interface's defaults from
   `Desugar.link_program`, which the batch driver runs on the whole program and the REPL
   never ran: `greet` was unbound at run time. `link_loaded` now links a loaded file and
   the modules its imports pulled in, each with the other as context, at the three
   file-load sites (plain REPL, TUI, TUI reload).

Test: `grant_default_method` is off `repl_unsupported` in `test/run_cap_conformance.ml`;
its REPL mode passes (all five modes pass).

Not fixed: the JIT REPL (without `MARCH_REPL_INTERP=1`) still cannot call an interface
method of a loaded file's impl, even with the interface in the same file. That predates
this fix and is filed as `specs/todos/2026-12-14-jit-repl-loaded-interface-method-unknown-callee.md`.
