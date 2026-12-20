# A call constructor across the module export bridge

Typed `Actor.call` (specs/progress/2026-12-18-typed-actor-call-typecheck.md) marks a call
handler's constructor with `ctor_info.ci_reply`. The export bridge
(`ExCtor` in `lib/typecheck/typecheck.ml`) carries a constructor's name and arity only and
sets `ci_reply = None`, so a module that sees an actor only through that bridge would treat
its call constructors as plain messages: `Actor.call(pid, Other.Get, t)` reports
`call_not_a_request`.

Not observed: a typed call to an actor in another module of the same program works in
both backends when the modules are loaded together (`MARCH_LIB_PATH`). Find which builds
reach constructors through the bridge (a separately checked forge dependency, the LSP's
per-file check) and write a fixture for one.

Done when: such a fixture calls a typed handler of an actor in another module, and it
compiles and runs in both backends.

## Closed 2026-12-20: no build reaches a call constructor through the bridge

`ExCtor` is made in one place, `Module_registry.extract_exports`, from a `DType`'s variants.
An actor's message constructors are registered from its `DActor` by the typechecker
(`register_actor_ctors`), and `extract_exports` exports nothing for a `DActor`. So the
bridge never carries an actor's constructors, typed or not, and `ci_reply = None` there is
never a call constructor. The routes checked:

- One program, and a dependency on `MARCH_LIB_PATH` (what `forge` uses): the resolver
  loads the other module's declarations into the program, so its actor is checked with
  it. Fixture `test/imports/typed_call_lib` (entry + `lib/store.march`): a typed call with
  a payload, one answering `String`, and one that abandons, compiled and interpreted.
- The REPL: a module typed at the prompt or brought in with `:load` is registered with
  `extract_exports` (no actor constructors) and also checked with `check_decl`, which
  registers them. Checked by hand on the interpreter REPL: `Actor.call(p, Store.Bump(5),
  1000)` gives `Ok(5)` both ways. `--jit` does not run actor programs.
- The LSP loads the stdlib and the workspace like the compiler (`lsp/lib/analysis.ml`);
  not run here (its libraries are not installed in this container).

`--target js` has no `actor_call` yet, so the fixture is not run there.

The comment at `ci_reply = None` in `Typecheck_env.load_module_into_env` now says why.
