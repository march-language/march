# An extern's Int result outside 63 bits panics

Fixed 2026-12-13, from a downstream bug report ("Calling C code that returns a
64-bit integer silently wraps values beyond ±2^62").

An `extern` declared to return `Int` gets a C `int64_t`; March's Int is 63
bits. A value outside [-2^62, 2^62) wrapped silently: compiled, at the next
observation of the register (the lazy int63 normalisation); interpreted, in
`Int64.to_int` (`Eval.ffi_unmarshal_iv`). That disagrees with Int arithmetic,
which panics on overflow.

Now both panic with ``extern `<c symbol>` returned <v>, outside Int's range``:

- Plain externs: `Llvm_toplevel.register_externs` maps such an extern to a
  wrapper, `<sym>..march_i63`, emitted by `emit_extern_declares` (internal,
  alwaysinline) that calls the C symbol and checks the result with a shift pair.
  Going through `extern_map` means direct calls, the extern used as a function
  value (its `$clo_wrap` trampoline) and REPL fragments all get it. Not for the
  runtime's own `march_*` symbols.
- `blocking` and `raises` externs: their call wrappers check inline
  (`Llvm_calls.emit_int_range_check`; for `raises`, the Ok payload).
- Runtime: `march_ffi_int_range_panic` (march_runtime.c; a trap in the WASM
  runtime).
- Interpreter: `dynamic_ffi_call` checks a direct Int return and a `raises` Ok
  Int payload.

Test: `test/test_codegen.ml` "an extern's Int result outside 63 bits panics
(plain, value, blocking, raises)", interpreter and compiled, through
`ffi_test_dbl` and a new `ffi_raise_dbl` (runtime/march_ffi.c).

Not covered: `--jit` cannot call externs at all (Unknown_callee), with or
without this change.
