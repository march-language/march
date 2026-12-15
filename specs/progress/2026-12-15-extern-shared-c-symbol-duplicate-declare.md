# Two externs binding one C symbol failed to compile

Found while adding `--jit` coverage for the extern shapes that
`test_jit_file_extern` (e5ddcc6c5) does not exercise.

`Llvm_toplevel.emit_extern_declares` emitted one `declare` per extern decl,
and (since the Int range check, 2026-12-13) one `<sym>..march_i63` wrapper per
plain Int-returning extern. Two decls sharing an `ed_c_name` (two March names
for one C function, or a plain and a `blocking` binding) therefore declared
or defined the symbol twice, and clang / LLVMParseIRInContext rejected the
module: "invalid redefinition of function". The interpreter, which looks
symbols up by name, ran the program. The `declare` half predates the range
check.

Fix: each C symbol is declared once (the first binding's signature wins, as a
preamble-declared symbol already did), and each wrapper defined once.

Tests:
- test/test_codegen.ml `test_extern_shared_c_symbol`: plain + plain + blocking
  bindings of `ffi_test_dbl`, interpreter and compiled.
- test/test_jit.ml `test_jit_file_extern_shapes` (clang and ORC): an extern
  passed as a value, `blocking`, `raises` (Ok and Err), libc `labs` and
  `sqrt` with no shim, and the Int range error.
Both fail without the fix.
