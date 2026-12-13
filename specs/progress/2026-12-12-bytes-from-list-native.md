# `Bytes.from_list` is one native pass, and panics the same way on every engine (2026-12-12)

## Problem

`Bytes.from_list` built a one-character String per byte (`byte_to_char`),
reversed the list and joined it (`string_from_chars`): about 39 ns a byte,
661 µs for 16 KiB compiled. After the remote actor-message path moved to Bytes
(specs/progress/2026-12-12-node-send-bytes-path.md) it was the largest single
cost left there: `Node.payload` calls it on every delivery.

It also did three different things with a value outside 0..255
(specs/todos/2026-11-11-bytes-from-list-out-of-range.md): the interpreter
raised a `byte_to_char` error, compiled code kept the low 8 bits, and JS wrote
several bytes per bad value.

## Change

A builtin, `bytes_from_list : List(Int) -> Bytes`, and `Bytes.from_list` is
now just a call to it:

- C: `march_bytes_from_list` (`runtime/march_extras.c`): count, then check and
  copy into the String, wrapped with `bytes_wrap`. A bad value is
  `march_panic_user` with `Bytes.from_list: <v> is not a byte (0..255)`.
- Interpreter: `bytes_from_list` in `lib/eval/eval_builtins.ml`, same message.
- JS: `march_bytes_from_list` in `runtime/march_runtime.mjs`, same message;
  `lib/tir/js_emit.ml` maps the name.
- Tables: `builtin_bindings`, the `llvm_builtins.ml` row and `PDeclare`,
  `defun.ml`'s builtin names, `borrow.ml` (`[true]`: it only reads the list),
  and the pinned preamble golden in `test/test_codegen.ml`.

The WASM runtime has neither the new builtin nor the `byte_to_char` /
`string_from_chars` pair the old version used, so `Bytes.from_list` was not
available there before either.

## Result

16 KiB compiled: 661 → 46 µs (~2.8 ns a byte, mostly the list walk).

All three engines answer a bad value with the same panic, caught text
`panic: Bytes.from_list: 256 is not a byte (0..255)`. The rest of the todo's
decision (refine the parameter to `List({Int | _ >= 0 && _ <= 255})` and
register `Bytes.from_list` as a contracted panic) is still open there.

## Tests

`test/test_codegen.ml`, "Bytes.from_list panics on a value outside 0..255
(interp, compiled, JS)": values, the empty list, UTF-8 bytes, and three bad
values (256, -1, 1000), required byte for byte the same on the interpreter,
compiled code and node.
