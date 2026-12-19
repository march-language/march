# `[P1]` `string_to_int` accepts a different grammar in the interpreter and compiled (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

`String.to_int` is documented as "Parse `s` as a decimal integer".

| input | interpreter | compiled |
|---|---|---|
| `" 1"`, `"\t1"` | Err | `Ok(1)` |
| `"1_000"` | `Ok(1000)` | Err |
| `"1_"` | `Ok(1)` | Err |
| `"0x10"` | `Ok(16)` | Err |
| `"0b11"` | `Ok(3)` | Err |
| `"0o7"`, `"0u7"` | `Ok(7)` | Err |
| `"0x7fffffffffffffff"` | `Ok(-1)` | Err |
| `"12\0abc"` | Err | `Ok(12)` |

Cause: `lib/eval/eval_builtins.ml` (the `string_to_int` builtin) uses OCaml `int_of_string`,
which takes `0x`/`0o`/`0b`/`0u` prefixes and `_`; `runtime/march_runtime.c` uses `strtoll`,
which skips leading whitespace and, because it tests `*end != '\0'` rather than
`end == data + len`, stops at an embedded NUL. Neither is the documented grammar.

Callers that inherit the split:
- `Yaml.parse` (`coerce_scalar`): `a: 0x1F` is `YInt(31)` interpreted and `YFloat(31.)` compiled;
  `0o17`, `0b101`, `1_000` are ints interpreted and strings compiled.
- `Uri.parse`: `http://h:0x50/x` has port `Some(80)` interpreted and host `"h:0x50"` compiled;
  `http://h: 80/x` the other way round.
- `Decimal.from_string("0x1F")` is 31 interpreted and 0 compiled; `" 1.5"` is 0.0 and 1.5.
- `DateTime.parse` (see the todo on signs in its digit fields).

Fix: one hand-written decimal grammar (optional `-`, then digits, whole string by length) in
both backends, the JS runtime included.

## Resolution (2026-12-18)

`string_to_int` is `Some(n)` exactly when the whole string, by length, matches
`[+-]?[0-9]+` and `n` fits the target's Int. Each backend hand-scans it:
`lib/eval/eval_builtins.ml` checks the grammar before `int_of_string` (the
narrow-host branch is kept), `runtime/march_runtime.c` and
`runtime/march_runtime_wasm.c` scan by length (no whitespace skip, no NUL stop;
the range check runs before each `acc * 10 + d`, so a 20-digit input such as
`18446744073709551620` cannot wrap the accumulator into a wrong `Some`),
and `runtime/march_runtime.mjs` tests the regex before `Number` (`+5`, `007`, `-0`
now accepted; `-0` reads as 0; past 2^53 - 1 is still `None`).

`Yaml.parse` (`coerce_scalar`) reads `0x[0-9a-fA-F]+` and `0o[0-7]+` itself
(YAML 1.2 core schema; a hex value past the Int range falls through to the float
reader, like a too-big decimal), accepts `.inf`/`+.inf`/`-.inf`/`.nan` (and the
`.Inf`/`.INF`/`.NaN`/`.NAN` case forms), and calls `string_to_float` only on text
that starts with a digit or `.` after an optional sign, so `inf`, `-inf`,
`infinity` and `nan(1)` are strings. `Yaml.to_string` writes non-finite floats as
`.inf`/`-.inf`/`.nan` so they read back as floats.

Pinned by `test/native/string_to_int_grammar.march` (compiled, interpreted,
`--target js`), `test/native/string_to_int_range.march` (63-bit bounds; compiled
and interpreted), the `NumberSpellings` block of `test/stdlib/test_yaml.march`,
and the to_int rows of `scripts/test-wasm-runtime.sh`.
