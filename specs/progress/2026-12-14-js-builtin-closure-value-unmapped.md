`[P3]` JS target: a builtin passed as a closure value escapes the unmapped-builtin check

`lib/tir/js_emit.ml` fails the compile with "builtin `X` has no JavaScript-target
implementation" only for a builtin it sees in a direct call (`ctx.unmapped`). A builtin
referenced as a first-class value (passed to a higher-order function after defunctionalization)
is emitted as a bare identifier, so the program compiles and throws `ReferenceError: X is not
defined` at run time. `try_finally` was one (found while adding the Diagnostics builtins,
`progress/2026-11-07-diag-builtins-js.md`; it now has a closure wrapper const). The check should
also cover builtin names emitted as values, or every value-position builtin should get a
`wrapper` const.


## Fixed (2026-12-14)

Cause: `emit_atom` emitted a builtin in value position as a bare name. Only the
builtins with a preamble wrapper const (`int_to_string`, `try_finally`, ...) were
defined, so any other compiled, then threw `ReferenceError` at run time; and the
unmapped-builtin check never saw it, since it only runs on direct calls.

Fix (`lib/tir/js_emit.ml`): a name in value position with a function type that is no
local, parameter or local fn, and is a builtin by the typechecker's table
(`Typecheck_builtins.builtin_bindings`; `Builtin_table` misses the Simd builtins), is
emitted by `emit_builtin_value` as `{ _0: ($_, $bv0, ...) => <direct call> }`, where the
direct call is what `emit_val` emits for `EApp`. So every builtin the direct-call path
handles works as a value, and one it cannot is recorded as unmapped and fails the
compile with the existing message. The preamble's wrapped names
(`wrapped_builtin_values`, with the int lists hoisted to share them) keep their consts.

Test: test_codegen "a builtin used as a value works on JS (interp, compiled, JS)":
`string_trim` via a `let` and `string_reverse` through `List.map` print the same on the
three engines (it failed on the old emitter with the ReferenceError), and a
`simd_i32x4_splat` value fails the JS compile naming it.
