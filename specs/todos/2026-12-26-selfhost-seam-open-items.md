# selfhost: what the seam at `Parse.module_` still lacks

Logged 2026-12-26.

`MARCH_FRONTEND` makes the compiler parse through the frontend written in
March (`specs/progress/2026-12-26-selfhost-frontend-seam.md`). Before it
could be the default:

1. **Depth.** The frontend program runs on the runtime's 1 MiB task stack
   (`MARCH_STACK_MAX`, `runtime/march_scheduler.h`). A list literal is one
   nested `Cons` per element; with `--opt 2` the program reads 1000 elements
   and dies on 5000, and the same for an expression nested that deep. The
   compiler then stops with "the frontend exited with status 139". The OCaml
   parser reads 20000. Fix: a larger or configurable stack for a program's
   main task, or loops in the parser's list rule and the generated writer.
   See also `2026-12-25-selfhost-ast-json-deep-list-overflow.md`. Then add a
   long list literal to the `wire` and `seam` groups.
2. **A process per parse.** Each `Parse.module_` call starts the program and
   passes text through two temporary files. The language server and the REPL
   need the March code in the compiler's own process, which needs a way to
   link compiled March into an OCaml program.
3. **The REPL entry points** do not cross
   (`2026-12-25-selfhost-repl-entry-points.md`), nor does `ty_of_lexbuf`.
4. **A rejected text is parsed twice** by `Parse.module_of_lexbuf`, because
   its callers catch the OCaml parser's exceptions. Moving those callers to
   `Parse.module_` removes the second parse.
5. **Not run with the switch on:** the full compiler, eval, codegen and
   stdlib suites, and the oracles. Note that cached results are served
   without parsing, so such a run needs a fresh `HOME` and cwd to mean
   anything.
6. **Shipping.** Nothing installs `march-frontend`; only `dune build` makes
   it. forge finds `forge-march` next to its executable
   (`forge/lib/march_program.ml`); the same could be done here.
