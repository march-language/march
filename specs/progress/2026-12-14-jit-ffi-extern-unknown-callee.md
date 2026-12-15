`[P2]` `march --jit --ffi-c`: a program calling its own `extern` fn was an ICE: fixed 2026-12-14.

**Symptom.** `march --jit --ffi-c shim.c ffi.march`, where `ffi.march` declares
`extern "shim" : Cap(Ffi) do fn id_raw(x : Int) : Int = "shim_id" end` and calls it from
`main`, died with `Llvm_calls.Unknown_callee("`id_raw` (called from
`march_jit_user_main_1`) is not a function in scope and not a runtime builtin")`. The same
file ran with `--compile --ffi-c` and with the interpreter's `--ffi-so`. Found by an
external field report (2026-12-13, nightly-20261213).

**Cause.** Two gaps, both on the whole-program `--jit` path only (the REPL's module-load
path already had both, from the Chronos notebook fix):

1. `Repl_jit.run_program` called `Llvm_emit.emit_fns_fragment` without `~ffi_externs`, so
   the fragment never registered (`register_externs`) or declared the program's externs.
2. `bin/main.ml`'s `jit_run` branch never called `setup_interpreter_ffi`, so the `--ffi-c`
   sources were never built into a shim `.so` and `ffi_shim_so` stayed `None` (only an
   explicit `--ffi-so` reached `Repl_jit.create ~extra_libs`). Fixing (1) alone moved the
   failure to the dynamic loader: `symbol not found in flat namespace '_shim_id'`.

**Fix.** Pass `~ffi_externs:tir.tm_externs` in `run_program`, and call
`setup_interpreter_ffi ()` before `Repl_jit.create` in the `--jit` branch. The JIT now also
gets the extern `Int` range check compiled code has (an `int64_t` 2^62 stops with
"extern `shim_big` returned 4611686018427387904, outside Int's range").

Test: `test/test_jit.ml` `test_jit_file_extern`, clang and ORC backends (group `jit_file`):
a program with two externs (1 and 2 args) run under `--jit --ffi-c`. Both failed before the
fix (the ICE, then the loader error) and pass after.
