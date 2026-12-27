# Browser islands: `~H` holes and `Json.parse`

An island (`--target wasm32-unknown-unknown`) that used a `${value}` hole in `~H`
or called `Json.parse` failed to link: `undefined symbol: march_html_escape_ctx`,
`march_iolist_leaf`, `march_string_byte_at`. With those added the linker asked for
`march_char_from_int`, `march_json_parse_fast` and `march_value_to_string`.

## Fixed (2026-12-27)

**`~H` holes run the native code.** The escapers are a security boundary, so the
browser runtime has no copy of them:

- `runtime/march_runtime_wasm.c` includes `runtime/march_ctx_escape.c`. The macro
  `MARCH_CTX_ESCAPE_FREESTANDING` replaces the few C library calls in it.
- The code that decides what a hole's value is (a String, an Int, an `IOList` to
  link or flatten, a value of erased type) moved out of `march_extras.c` into
  `runtime/march_html_hole.h`, which both runtimes include, as they already did
  `march_ctor_desc.h`.
- `Llvm_emit_html` and `Llvm_ctor_desc.id_for` no longer treat WASM apart. A user
  ADT, tuple, `Option` or list in a hole prints by name, and a hole whose type was
  erased is decided by the header type id. Compiled code already stamped that id
  on WASM; only the runtime half was missing.

`scripts/check-runtime-sources.sh` (Check 7) fails if the includes go away.

**Strings carry `MARCH_STRING_TAG`** in the browser runtime, as natively. Without a
tag, a String of erased type looked like constructor 0 of any type.

**`Json.parse`** uses the March parser in `stdlib/json.march`: `march_json_parse_fast`
answers `[]`, "not accepted here", as the interpreter and the JS runtime do. The
Char builtins, `string_chars`, `string_from_chars` and `show` of a list element were
added too.

Three bugs that these programs exposed:

- **A stack overflow overwrote static data.** `wasm-ld` gives a module 64 KiB of
  stack placed above its data. A dev build that released a JSON value 400 levels
  deep ran past the end and corrupted literals; later output was garbage. The driver
  now links with `--stack-first`, so an overflow traps, and a 1 MiB stack.
- **`march_drop_nested` recursed.** It now queues, as natively, so releasing a value
  nested 100,000 deep takes bounded stack.
- **`float_to_string` cut digits off** instead of rounding: `99.99` gave `99.989999`,
  and `1e21` gave `-9223372036854775808.`. It now computes the exact `%.12g` digits.

## Size

A counter that uses none of this: 14,113 bytes before, 14,366 after (dev build),
and about 6.3 KB with `--opt 2`. The linker drops what a program does not reach.
The island in `test/wasm/island.march` is 219 KB in a dev build; use `--opt 2`.

## Tests

- `scripts/test-wasm-islands.sh` (CI job `browser-repl`): drives an island through its
  exports under Node, and runs the native runtime's own golden programs for holes and
  escapers (`test/native/h_*.march`) on wasm32, byte for byte against the same
  `.expected` files. `test/wasm/holes.march` puts 29 hostile strings in every context,
  `json_parse.march` covers valid and invalid JSON, `floats.march` 2,033 floats; those
  are compared with a native build. It also limits the counter's size.
- `test_builtin_compiled_lowering`: every runtime function the compiler declares is
  defined by the browser runtime with the same prototype, or is named in
  `runtime/wasm-missing.list`.

What islands still cannot use: `specs/todos/2026-12-27-wasm-islands-missing-builtins.md`.
