# Code that works at the top level of a program and not in a module

**Logged:** 2026-12-31. **Status:** done.

The entry file is unwrapped, so its code is the program's top level. The same code in a library, or in a
second test file, is in a module, and some of it behaved differently there. Because of that, a test run used
the empty main module (`lib/driver/test_program.ml`) only when it had to. Now it always does, and
`Test_program.needed` is gone.

## What the todo listed, and the cause of each

- **`derive Json` for two types in one module** (`test_derive_json_multi`). Not a difference: the file did not
  compile at the top level either. `match from_json(j) do Ok(p) -> p.x` reads a field and names no type, so the
  decoder was unknown. Compiled code stopped with "ambiguous interface-method call", and the interpreter ran the
  last type's decoder and gave a decode error. A field read from a decoded value is now remembered
  (`need_field`), and at the end of the declaration the one record type that derives Json and has the fields is
  taken (`Typecheck_unify.settle_json_records`). Only types of the call's module and the modules around it count:
  what a library's call means must not depend on the program that loads the library.
- **Undefined `@TestDeriveJson.shape_missing_args`** (`test_derive_json`). A module's `let` is a function with
  no parameters, and a read of it was a bare variable. Mono compiles a generic function only for a call, so a
  `let` whose type has a variable left (`let e = Err("x")`) was dropped and its reads were not. Any library had
  this. See "Module-level lets". The file itself still does not compile, at the top level or in a module: nothing
  says what `shape_missing_args` decodes to.
- **Types with one short name** (`test_same_short_name_types`). The first pass of the typechecker registered the
  impls of a module's own level only, so a library's nested modules had none (`register_module_impls`).
  In the interpreter, a module's own `type Option` took the builtin's `Eq` slot, so `Some(1) == Some(1)` was
  false, and `C.Box`, written inside `Lib`, was looked up as a top-level `C` (`Eval.shared_ctor_tag`). Compiled,
  the second one read a field at the wrong type: a crash (`Lower_state.absolute_ctor_name`).
- **A handler table and `main needs`** (`examples/http_test.march`). The entry's `main` is not a bounded
  function, and a library's is. The bound check refuses any call of a function value out of a list or a record.
  It now looks again, following values through calls (`March_caps.Cap_flow`), and accepts when every function
  invoked was made in the bounded function's reach, where it is charged already. A value from a parameter's
  contents, a store, a message, or the result of another function value is refused as before.
- **No `non_tail_recursion` in a library.** A library file's own functions call each other by bare names, and the
  check looked for `Lib.f`. The error for unbounded recursion was missing too, not only the warning. In a library
  that one is a warning as well: `forge/march` alone has nine such functions, all with a bounded depth, and an error
  would stop every program that depends on a library like it. This difference is left on purpose.
- **The `ambiguous_constructor` hint.** An entry type named like a library type shadows it, a module's did not
  (`all_ctors_named`). Also, a nested module's constructor is registered under its module's short name and its full
  path, and the two counted as two candidates even where the type was known (`lookup_ctor_in_type_unique`).

## Module-level lets

Compiled, a library's `let` was computed again at every read, an entry's once per call of the function that reads
it. `let server = start()` in a second test file was another server at each use. `lib/tir/module_lets.ml` gives a
library's the entry's rule. The initialiser goes into the function only within one module, because a capability is
charged to the module that wrote the code and a granted package's code runs under its grant. Another module's `let`
stays a call, made once per function. It is computed where it is first needed, except in a test or setup block,
which runs once and computes its lets first, as before.

Computing it once per program is still open: [todo](../todos/2026-12-26-compound-module-let-computed-once.md).

## Also found

- A constructor two modules down (`C.D.Dp`) was unknown inside a library; so was `spawn(C.D.Counter)` in the
  interpreter.
- The interpreter evaluated modules in the order they were found, so a library's `let x = Zz.start * 2` stopped the
  run with an unbound variable. A module now comes after those that its `let`s need (`lib/eval/module_order.ml`).
- `--target js`: an error location for a function in a module had no file and line (`Js_emit`'s `fn_lines`).
- An entry `let` was computed again by a library's `main`: any function named `main` was taken for the entry's.
- The interpreter ran a test without the module prefix that its constructors are looked up with.
- **`setup` in several test files.** A test binary has one setup function, so `forge test` ran the last file's
  `setup` before every file's tests, and one `setup_all`. Each test now runs its own file's, and each file's
  `setup_all` runs once (`Lower_tests`).
- **What the desugar pass reports was dropped for a library**: an unknown `derive`, `derive Json` of a type with a
  capability in it, `satisfy` without its function, two actors with one name, and the ~H warnings. The program built.
  The resolver desugared a library file without a place for its diagnostics. It keeps them with the file's cached
  entry now and reports them for each file it loads (`Resolver.report_desugar`).
- **Default arguments.** `fn f(a, b \\ 1)` is declared as `f$1` and `f$2`, and lowering looked for the written name as
  it stands, which is right for the entry only. `Lower_state.default_arg_variant` looks it up from the calling module
  outwards. Selective imports and `impl` bodies had the same gap, the second one in the entry too.
- A record type with a record in it, written as literals, was not recognised inside a module, because its field's type
  was looked up by its bare name (`Mono`, `declared_record`).
- **Names of enclosing and later modules.** In a library, `A.x` was unknown inside `A`'s own submodules, and so was
  `A.Ctor` above `A`. Types were already looked up outwards (`lexical_qualified_type`); values and constructors are now
  too (`Typecheck_env.lexical_lookup`).
- **A library function named like a builtin.** The emitter gives an unqualified call to any module's function with that
  last name, so the standard library's own `string_reverse(s)` ran a library's `fn string_reverse`. A bare builtin
  name is the builtin (`Llvm_prepass`).
- **`to_string` and `==` on a module's type inside another type.** A value's type has the short name and the
  declaration the full one. The descriptors behind `to_string` and the test for a hand-written `Eq`
  (`Mono.needs_eq_dispatch`) looked up the exact name only: `Box(true)` printed `Box(1)`, a record printed `#<tag:0>`,
  and a derived `==` ignored the field's own `Eq`.
- **The interpreter was about three times slower in a module.** Only the entry's environment had a hash table, so a
  name used in a module was searched for in a list with every name of the program. A finished module environment now
  starts with a table of itself (`Eval.with_scope_table`).
- A test's capabilities were charged to the entry module. They are charged to its own.

## Left as it is

- A library type that shares its short name and a constructor's name with another module's type (a second `Tree` with a
  `Node` beside `OrderedMap`'s) is freed without what it holds, so a dropped value leaks. The entry's own type does
  not have this. `Drop.colliding_union` does it on purpose: the tag of such a cell does not say which type it is.
- A module that declares its own `type Option(a) = Some(a) | None` and also matches a standard `Option` with a bare
  `Some(x)` stops with "no pattern matched", compiled and interpreted; in the entry it works. A constructor is tagged by
  the module that writes it, and here the type has to decide.
- A type's name on the wire (`@[remote]` messages, RPC hashes) has its module path, so it is longer in a library.
- `from_json` whose target nothing determines: the interpreter runs the last derive, compiled code refuses it.

## Tests

`test/entry_and_module/run.sh`: each program as the entry file, as a library and as a test file, checked,
interpreted, native and JavaScript. `test/test_cap_fn_bounds.ml`, "a traced invocation".
`test/imports/default_args`: default arguments through each kind of import.
