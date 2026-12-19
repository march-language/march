# `[P3]` A user module named like a legacy stdlib module (Config, List, Math…) is never preferred under `use`, even at the conventional path (2026-12-19)

Found in review of PR #1581 (`use Yaml.*` / `use Toml.*`).

For the 58 names of the resolver's old hand-kept stdlib list (`legacy_stdlib_module_names` in
`lib/resolver/resolver.ml`: List, Map, Math, Json, Config, Test, …), `use M` / `import M` never
consults the user's files: a `config.march` declaring `mod Config` beside the program is
ignored and the import binds to the stdlib `Config` (`Config.mine` reports "does not export";
a user function with the stdlib's signature is silently replaced by the stdlib one). The same
user module is preferred when it comes from `MARCH_LIB_PATH` (step-2 auto-discovery loads it),
so the outcome depends on where the file sits. For every other stdlib name (Parser, Node,
Task, …) the user's file wins wherever the resolver finds it (`user_provides`).

The resolver's own doc comment used to promise "a user file with the same conventional
filename always wins". #1581 kept the legacy behaviour exactly, as a bug fix should.

Trade-off for a fix: preferring a conventional `list.march` / `math.march` beside the entry
means a stray file of that name (a fixture, a scratch file) starts shadowing the stdlib module
for every program in that directory. A `list.march` declaring a partial `mod List` then breaks
`use List.*` with `missing_impl` errors across the stdlib, and a `math.march` with a
same-signature `abs` silently changes results. A tree-wide scan (as for the other names) is
worse: `test/native/entry_module_named_list.march` would replace `List` for every program
under `test/`. Options: prefer the conventional file only, with a warning naming both
modules; or keep the stdlib and warn that the user module is shadowed.

Pinned today by `test/test_compiler.ml` (resolver group) "a conventional math.march / list.march
beside the entry does not replace the stdlib" and `test/imports/legacy_math_shadow/` (prints the
stdlib's `1.5`); a fix changes those on purpose.
