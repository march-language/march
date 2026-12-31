# The first `--jit` run forgot the program's typed remote calls

**Symptom.** With no cached JIT prelude, `march --jit` panicked on `Node.schema_of(fn (_w : T) -> ())`:
"this call was not resolved by the compiler". A run with a warm cache worked.

**Cause.** The typechecker records the message type of each typed remote call in `Json_dispatch`. With a cold
cache, `Repl.maybe_precompile_stdlib` checks the stdlib after the program, and every check starts with
`Json_dispatch.reset ()`. `Repl_jit.run_program` checks the program again through `check_module_with_env`, which
does not record these calls, so they were lowered as calls to the unresolved function.

**Fix.** The precompile runs inside `Json_dispatch.isolated`, next to `Typecheck_nominal.isolated`, which is there
for the same reason.

**Test.** `test_jit`: "Node.schema_of on a cold cache under --jit". `test/entry_module/accept/wire_schema` found it.
