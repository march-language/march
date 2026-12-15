`[P3]` No named way to get Float infinity or NaN: fixed 2026-12-14.

**Symptom.** Float division by zero stops the program by design (specs/lang/core-march.md,
δ-Div-0F; #1379 made `--target js` match). An external field report (2026-12-13) read that as
an IEEE bug and produced NaN and -inf with `Math.sqrt(-1.0)` and `Math.log(0.0)`. The
`float_infinity`/`float_neg_infinity`/`float_nan` builtins existed (interpreter, native, JS;
`Gen.float_special` uses them) but no stdlib name or doc page led to them.

**Fix.** `Math.infinity()`, `Math.neg_infinity()` and `Math.nan()`, thin wrappers over the
builtins, with doctests; their docs point at `float_is_nan` / `float_is_infinite` for
testing. A new "Float division, infinity and NaN" subsection in
`specs/lang/type-system.md` says division by zero is an error and names these.

Deliberately not added: `Math.is_nan` / `Math.is_infinite`. `Math` already uses `is_nan` as a
refinement predicate (`min_float`, `clamp_float`, the `*_comm` lemmas), and a module fn of
the same name risks being resolved in its place by the refinement checker.

Test: `test/stdlib/test_math.march` "infinity and nan" (5 tests), passing interpreted,
compiled (`--compile --test`) and on `--target js`.
