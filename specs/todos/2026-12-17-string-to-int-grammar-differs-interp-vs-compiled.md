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
