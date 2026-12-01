`[P3]` JS target: Float division by zero gave Infinity/NaN instead of stopping: fixed 2026-12-01.

**Symptom.** `x /. 0.0` (or `-0.0`) is specified to stop with "division by zero"
(`specs/lang/core-march.md`, δ-Div-0F). The interpreter and native code
(`march_checked_fdiv`) did; `--target js` printed `inf`, `-inf` or `nan` and went on, for a
constant divisor and a computed one, with `/.` and with `/` on Float operands.

**Cause.** `lib/tir/js_emit.ml` tested the divisor for Int `/` and `%` (#1194) but let every
other `/` fall through to the generic infix arm, a plain JS `/`.

**Fix.** `emit_float_div` emits `(b === 0 ? march_div_zero() : a / b)`, the same shape as
the Int arms. `=== 0` holds for `-0.0` too. Any `/` that is not known to be Int takes this
arm; a nonzero quotient is unchanged.

`lib/tir/fold.ml` already leaves a literal zero divisor unfolded (#1169), so the check also
covers literals.

Test: `test/test_codegen.ml` `test_compiled_float_div_zero_literal`, which gained a JS half
and rows for `0.0 /. 0.0`, a computed divisor and the `/` spelling.
