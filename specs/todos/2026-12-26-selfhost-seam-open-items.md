# selfhost: what the seam at `Parse.module_` still lacks

Logged 2026-12-26.

`MARCH_FRONTEND` makes the compiler parse through the frontend written in
March (`specs/progress/2026-12-26-selfhost-frontend-seam.md`). Before it
could be the default:

1. **Long list literals are slow.** The depth limit is gone
   (`specs/progress/2026-12-26-main-stack-limit.md`), but a list literal is
   one nested `Cons` per element and the generated writer builds one string
   per level, so the time is quadratic: 5000 elements take 0.3 s, 20000 take
   10 s (the OCaml parser: no visible time). Fix: have
   `lib/wire/gen/gen_wire.ml` emit a writer that appends pieces to one list
   and joins once.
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
