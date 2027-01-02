# selfhost: what the seam at `Parse.module_` still lacks

Logged 2026-12-26.

`MARCH_FRONTEND` makes the compiler parse through the frontend written in
March (`specs/progress/2026-12-26-selfhost-frontend-seam.md`). Before it
could be the default:

1. **Long list literals are slow.** Done 2026-12-31: the generated writer
   collects pieces and joins them once. 20000 elements take 0.2 s, not 7 s.
2. **A process per parse.** Done 2027-01-01: `MARCH_FRONTEND` may name a
   library, `selfhost/bin/march-frontend.so`, called in the compiler's own
   process (`specs/2026-12-31-march-parser-in-process.md`).
3. **The REPL entry points.** Done 2027-01-01
   (`specs/progress/2027-01-01-selfhost-repl-entry-points.md`).
4. **A rejected text is parsed twice** by the `*_of_lexbuf` functions of
   `Parse`, because their callers catch the OCaml parser's exceptions. Moving
   those callers to the text forms removes the second parse.
5. **The suites with the switch on.** Done on Linux 2027-01-01: compiler,
   codegen, eval, stdlib, errors, test reports, snapshots and the language
   server all pass with `MARCH_FRONTEND` naming the library. Not done on
   macOS, and no CI job does it. Cached results are served without parsing,
   so such a run needs a fresh `HOME`.
6. **Shipping.** Nothing installs `march-frontend`; only `dune build` makes
   it. forge finds `forge-march` next to its executable
   (`forge/lib/march_program.ml`); the same could be done here.
