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

## Measured (2026-12-22)

With a patched resolver, over the 22 tracked `.march` files (stdlib, tests, examples, forge,
bench, specs; `share/march` left out) that `use` / `import` / `alias` one of the 58 names,
`--check` output compared:

| rule | files where a user module wins | outcome |
|---|---|---|
| conventional file only (`math.march` in a search directory, declaring `mod Math`) | 1 | `test/imports/legacy_math_shadow/main.march`, the pin: prints `99.` instead of `1.5` |
| also scan the tree for any file declaring the module, as the other stdlib names do | 6 | the pin, plus 5 that stop compiling: `t37_use_all_stdlib_module`, `t38_use_selector_named_import`, `t467_stdlib_same_short_name_types_coexist` (`specs/lang/types/accept/`), `test/native/shell_node.march`, `test/native/shell_node_skew.march`; each picks up an unrelated entry file declaring `mod List` or `mod Logger` |

Nothing in stdlib, examples or forge changes under either rule. Only one other tracked
file has both a conventional name and the module (`test/errors/deps/dep_module_conflict_2/weather/csv.march`,
a dependency root, which nothing imports with `use`).

What a user sees, with the file beside `main.march`:

| program | today | conventional file wins | same file on `MARCH_LIB_PATH` today |
|---|---|---|---|
| `config.march` (`mod Config`, one fn), `use Config` | error: `Config` requires `Cap(IO.Mut)` | works | works |
| `env.march` (`mod Env`), `use Env.{port}` | error: `Env` requires `Cap(IO.Process)`, does not export `port` | works | works |
| `list.march` (partial `mod List`), `use List.*` | error: `second` is unknown, unused import | error: `List(Int)` does not implement interface `Eq` (in generated code) | the same error |

**Recommendation:** prefer the conventional file, never the tree scan, and warn, naming both
files. It makes the answer the same beside the program as on `MARCH_LIB_PATH`, and the
errors it replaces blame the stdlib module for a file the user did write. The cost is the
partial `list.march` case, which fails either way, and a stray conventional file whose
functions have the stdlib's signatures (the pin), which the warning is for. A name the
prelude or generated code depends on (List, Option, Result, String, Map) could be refused
outright with that same message instead of failing inside generated code. Not shipped: which
module wins is the owner's call.

## Shipped (2026-12-22, owner-approved)

- `Resolver.user_provides`: for the 58 names, the conventional file in a search directory
  counts when it declares the module; the tree is still never scanned for them.
- `Resolver.stdlib_replacement` decides what loading a user module of a stdlib name does,
  wherever it was found (import, or discovery on `MARCH_LIB_PATH`): `Replaces` (the
  `stdlib_module_replaced` warning, for every stdlib name, through the resolver's new
  `on_warning`) or `Reserved` (the `stdlib_module_reserved` error, and the module is not loaded).
- Reserved outright: `List`, `Map`, `Option`, `Result`, `String`.
- For any other name, `lib/driver/stdlib_replace.ml` refuses the replacement when generated code
  calls the module, or when a stdlib function the program reaches calls a function the user's
  module lacks or has at another type. Before, those failed as errors in generated code, as
  "not a function in scope" from codegen, or not at all (a type error in a stdlib file is not
  shown).
- `march test`, `march gpu` and the debugger kept the stdlib's module beside the user's; they now
  drop it like a build. The REPL drops it from its session env and, since the JIT's prelude holds
  the stdlib's compiled functions, goes on in the interpreter, as `march --jit` does. The LSP
  drops it from the dependency env.
- Under dependency grants nothing changes: `dep_module_conflict` refuses any such module.

Not covered: `mod Config` typed at the REPL prompt itself behaves as before.

Tests: `test/test_compiler.ml` (resolver group), `test/imports/legacy_math_shadow/` (interpreted,
compiled, JS, `march test`), `test/errors/stdlib_module_{replaced_1,reserved_1..4}`,
`test/test_jit.ml` "a user module replaces a stdlib one".
