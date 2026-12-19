# `[P4]` The compiled `vault_ns_get` builtin arm has no test (2026-12-19)

Filed by the review of PR #1582.

The compiled `vault_ns_get` builtin arm in `lib/tir/llvm_emit.ml` calls the same `emit_vault_read`
as `vault_get`, which is tested (`test/native/vault_null_values.march`). But no user code can reach
it: the builtin is `stdlib_internal`, and the stdlib does not call it (`Vault.ns_get` goes through
`typed_whereis` + `get`). Its runtime half, `march_vault_ns_get_found` in
`runtime/march_extras.c`, has no caller in compiled code either.

Either:
- add a test that reaches it, for example a codegen unit test over hand-built TIR, checking that a
  boxed `Option(Option(Int))` answer calls `march_vault_ns_get_found` and a niche answer calls
  `march_vault_ns_get`; or
- delete the unused builtin and its runtime entry points.
