# The JIT REPL runs `use` imports and generic fns typed at the prompt

Fixed 2026-12-12. Items of specs/todos/2026-11-17-repl-jit-runs-no-conformance-fixture.md.

Three failures in `march repl` on the default (JIT) engine:

- **`use Foo.*` swallowed the next line.** `Multiline.ends_with_continuation` read a line
  ending in `*` as an unfinished multiplication, so the REPL waited for more input and then
  parsed `use Foo.*` and the next line together, a syntax error. A `*` right after `.` is
  now a glob, not an operator.
- **`use Foo.{twice}` typechecked but `twice(5)` failed with `Unknown_callee`.** Each prompt
  line is lowered on its own, and lowering's import table (`_use_aliases`) is rebuilt
  empty for every module, so the import was gone by the next line. `Repl_jit.register_use`
  records an accepted prompt `use` against the session's compiled fns, and each fragment's
  lowering starts its import table from that record (`Lower_state.repl_use_seed`, empty
  outside the REPL).
- **A generic fn declared at the prompt had no compiled body.** A fragment compiles a fn
  only at the types the fragment uses, and a declaration alone uses none, so `run_decl`
  failed with `no compiled body for `idf``. It now keeps the declaration
  (`Repl_jit.poly_decls`) and every later fragment carries it (`with_poly_decls`), so the
  fragment's lowering instantiates it at the types that line uses; an instance compiled by
  an earlier line is reused by name.

Already working on main by now, so only re-checked: a `mod` typed at the prompt and
`let y = one()` with `one` a prompt fn.

Tests: `test/test_codegen.ml` "use Foo.* is complete"; `test/test_jit.ml` "use Foo.{f} at
the prompt (JIT)", "use Foo.* at the prompt (JIT)", "a generic fn at the prompt (JIT)".
Each failed before its fix.

Not done: the capability conformance runner still runs its `repl` mode on the interpreter.
On the JIT, 28 capture/frame fixtures fail (11 crash). The todo lists them.
