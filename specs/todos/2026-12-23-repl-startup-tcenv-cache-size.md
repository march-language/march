# `[P2]` REPL start-up: the cached stdlib type environment is 20 MB and grows with every lemma

Every `march repl` session with a warm cache still spends about 0.6 s before `eval_decls`
(`[timing] tc_env cache hit`). PR #1639 raised it from about 0.41 s to about 0.58 s by adding
about 2,700 lemmas in four laws modules. Measured on one machine, 2026-12-23:

| part | before #1639 | after |
|---|---|---|
| `stdlib_content_hash` (Marshal of the whole stdlib AST + MD5) | 0.12 s | 0.17 s |
| `load_cached_tc_env` (unmarshal `stdlib_tcenv_*.bin` + type map) | 0.29 s | 0.40 s |
| size of `stdlib_tcenv_*.bin` | 13.9 MB | 20.5 MB |
| size of `stdlib_ast_*.bin` | 5.2 MB | 7.5 MB |

The stdlib doctest CI step starts one session per stdlib file that has doctests, so this is paid
87 times per run.

Ideas, none tried:

- Key the REPL's cache on what determines the stdlib declarations, as `get_stdlib_tc_env` in
  `bin/main.ml` does (`stdlib_decls_identity`), not on a Marshal of the AST. That removes the
  0.17 s hash.
- Do not store the type-map entries of lemma bodies in the cached blob: a lemma body is never
  lowered or run. Needs a check of who reads the type map for stdlib spans in a REPL session.
- Load the laws modules' type information lazily, on the first reference to the module.

- `Typecheck_builtins.file_is_stdlib` is a `List.mem` over about 150 stdlib paths that share a
  long prefix, asked per name lookup by the termination graph and the reflection pass: 12 of 243
  stack samples of a hello-world run on a machine without z3. A set, rebuilt when
  `stdlib_source_files` is replaced, removes it. It was left out of the start-up fix because it
  is on the compile path and wants a types-oracle run (about 50 minutes a pass on 4 cores).

Also related: the interpreter still binds each of the 2,700 lemmas as a closure at start-up
(about 0.08 s for the four laws modules after
`specs/progress/2026-12-23-repl-startup-lemma-modules.md`). Skipping them would change what a
prompt line that calls a lemma does under `MARCH_REPL_INTERP=1`, so it needs its own design.
