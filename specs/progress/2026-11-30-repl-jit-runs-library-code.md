# REPL JIT runs library code that calls C (Chronos in a Scroll notebook)

**Logged:** 2026-11-30 · **Status:** done

## Problem

March ML's Chronos-2 forecaster, imported in a Scroll notebook, could not run in
the REPL by either path:

- **Interpreter:** `FFI unmarshal: unknown type NativeF32Arr`. The interpreter's
  FFI does not marshal FP32 arrays (not addressed here; compiled cells are the
  supported path).
- **JIT**, a chain of independent faults, each found once the previous was fixed:
  1. `forge notebook serve` gave the cells' REPL no FFI flags, and the interpreter
     shim for a project with two `[[ffi.rust]]` crates failed to link: each Rust
     staticlib bundles its own Rust std, and force-loading both defined it twice.
  2. `Repl_jit.register_module_decl` emitted a module without its `extern`
     declarations (`tm_externs`), so each C function was an unknown callee.
  3. The FFI shim was loaded only by the interpreter, on its own first extern
     call; compiled fragments could not resolve its symbols.
  4. A registered module was emitted with only its own types. Constructor tags
     are assigned first-wins over the emitted type list, so it numbered a stdlib
     type differently from the precompiled prelude (a JsonStream `EvObjStart`
     built by the prelude never matched; SafeTensors reported "header must be a
     JSON object").
  5. Even with the session's types, importing a module with a type named like a
     stdlib type (`ScrollChart.Chart` vs `Plot.Chart`, `ForecastBacktest`'s
     types) made the stdlib type colliding in later fragments, which renumbers
     colliding types and forbids their unboxing, while the prelude kept its
     original numbering.
  6. The REPL printed a compiled `let`'s value through the heap printer, which
     crashed on a model record holding native arrays (exit 139).
  7. `MARCH_REPL_INTERP=0` selected the interpreter: any value did.
- **REPL input:** a comment containing `do` ("rows that do not parse") left the
  input waiting for an `end` (`Multiline.do_end_depth` counted comment words).

## Change

1. `forge/lib/cmd_notebook.ml`: `notebook_env_of_project` takes the project's
   `Cmd_build.ffi_flags_full` and passes them as `FORGE_NB_REPL_ARGS` (Scroll
   adds them to `march repl`). `bin/main.ml` `setup_interpreter_ffi`: with
   several static archives, each is force-loaded into a shared library of its
   own that the shim links against (one archive keeps the single-link path).
2. `Llvm_toplevel.register_externs` / `emit_extern_declares` (factored out of
   `emit_module`) are called by `Llvm_repl.emit_fns_fragment ?ffi_externs`;
   `register_module_decl` passes `tm_externs`.
3. `Repl_jit.create ?extra_libs` loads the FFI shim globally after the runtime;
   the REPL entry points pass `Eval.ffi_shim_so`.
4. `register_module_decl` emits with `ctx.loaded_tir_types` (the session's
   types, ending with the module's), as `run_expr`/`run_decl` do.
5. `Collision_set.frozen`: set by `Repl_jit.freeze_collisions` when the prelude
   loads (cache hit and miss), cleared by `cleanup`; while set,
   `Collision_set.compute` returns it, so every pass of every later fragment
   agrees with the prelude.
6. `Repl.jit_binding_text` prints a compiled binding's value only when its type
   is built from Int/Float/Bool/String/Char/Unit/Atom/List/Option/Result, and
   shows `<Type>` otherwise.
7. `Repl.interp_requested`: empty, `0`, `false`, `no` mean the JIT.
8. `Multiline.code_only` blanks comments and string literals before counting
   `do`/`end`.

Tests: `test/test_jit.ml` `repl_session` (a prompt-typed module's FP32 extern on
the JIT, with and without `MARCH_REPL_INTERP=0`; a module matching JsonStream
constructors; a `Chart` type beside `Plot.Chart` keeping stdlib tags),
`test/test_codegen.ml` (`do_end_depth` ignores comments and strings).

Verified: march_ml's `examples/scroll/forecast_live.scrollmd` with compiled cells
loads Chronos once and forecasts in the cell; its P10/P50/P90 match the compiled
`examples/forecast_chronos_csv.march` within 1.2e-6. The full notebook runs in
18 s compiled. ir-oracle: identical (the new paths only act inside a JIT session).
