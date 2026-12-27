# Browser islands: pure builtins that still do not link

`runtime/wasm-missing.list` names every runtime function that `march_runtime_wasm.c`
lacks. Most need an operating system. These do not, and a browser island can want
them. Each fails at link time with `undefined symbol` (tried 2026-12-27):

- **`Json.to_string` and `derive Json`'s encoder**: `march_json_encode_value`,
  `march_json_quote_string`, `march_json_number_string`. An island can parse its JSON
  state but not write it back; it has to build the text by hand. The native number
  writer needs `march_schubfach_table.h`; the code can be shared as
  `march_html_hole.h` is.
- **`Map` with String keys**: `march_poly_compare`. Strings now carry their tag, so
  the native function's logic works on wasm32.
- **`println` and other printing**: `march_print` is a no-op, but the capability check
  around it needs `march_cap_check_raw`, `march_cap_layers`, `march_cap_cwd` and
  `march_cap_realpath`. Decide what a grant means in a browser first: a stub that
  answers "allowed" would silently ignore a restriction.
- **`Base64.encode` / `decode`**, `String` code point functions, `int_pow`, typed
  arrays, and `map` / `fold` / `sort` on native arrays.

**Done when:** the first two link and match the native build in
`scripts/test-wasm-islands.sh`, and the rest are implemented or decided against.
