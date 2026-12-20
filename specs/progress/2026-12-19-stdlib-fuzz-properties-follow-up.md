# Stdlib fuzz properties: the cases #1578 did not reach (2026-12-19)

Task 25 of `specs/plans/2026-12-17-stdlib-fuzz-bugs-plan.md`. PR #1578 kept seven property
files from the 2026-12-17 fuzzing pass. This adds the cases named in the task that they
left out, all passing on main, 100 runs each, no fixed seed:

- `test/stdlib/test_fuzz_yaml.march` (new): block scalars (`|` and `>`, clip/strip/keep,
  trailing blank lines, LF and CRLF, under a key and as a sequence item, a following entry
  kept) against a model of the value; every core-schema spelling of `.inf`/`.nan`, bare and
  quoted.
- `test/stdlib/test_fuzz_encodings.march` (new): Toml rejects a leading zero in the integer
  part (`007`, `+01`, `00.5`, `01e2`) and accepts zero alone; Base64 standard and URL-safe
  round trips, a stray byte or a 4n+1 length rejected; Csv rows written with RFC 4180
  quoting (commas, quotes, LF, CRLF, non-ASCII) read back unchanged.
- `test/stdlib/test_fuzz_numeric.march`: `string_to_int` reads `int_to_string` (limits,
  `+`, leading zeros) and rejects spaces, `_`, `0x` and overflow; `Json.number_to_string`
  round-trips every finite Float through `string_to_float`; `float_to_string` round-trips
  short decimals.
- `test/stdlib/test_fuzz_collections.march`: `Set` joins the model check (contents,
  `contains`, `union`, `intersection`, `difference`, `is_subset`, `eq`). Also runs compiled.

Not a test: `Json.number_to_string(-0.0)` is `"0"` (as in JavaScript), so the Float round
trip compares values, not the sign of zero. Each new property was checked able to fail
(a deliberately false one was run and removed).
