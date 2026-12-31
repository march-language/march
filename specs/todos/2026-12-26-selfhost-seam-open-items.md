# selfhost: what the seam at `Parse.module_` still lacks

Logged 2026-12-26.

`MARCH_FRONTEND` makes the compiler parse through the frontend written in
March (`specs/progress/2026-12-26-selfhost-frontend-seam.md`). Before it
could be the default:

1. **Long list literals are slow.** Done 2026-12-31: the generated writer
   collects pieces and joins them once. 20000 elements take 0.2 s, not 7 s.
2. **A process per parse.** Each `Parse.module_` call starts the program and
   passes text through two temporary files. The language server and the REPL
   need the March code in the compiler's own process. An experiment does this
   with a shared library (`specs/2026-12-31-march-parser-in-process.md`,
   which lists what a real version needs).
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
