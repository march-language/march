# JS: `to_string` of a multi-parameter type printed a whole-number Float as an Int (2026-12-16)

Third bullet of `specs/todos/2026-11-07-js-test-runner-gaps.md` (the other two stay open
there). `to_string(Pair(1, 2.0))` for `type Pair(a, b) = Pair(a, b)` printed `Pair(1, 2)` on
`--target js` and `Pair(1, 2.)` natively and interpreted.

**Cause.** `to_string` without a `Show` impl is printed on JS by a generated `__show$N`
function (`show_fn` in `lib/tir/js_emit.ml`) that reads types statically, because a JS number
cannot say whether it was an Int or a Float. A declaration's fields mention its parameters as
type variables, and `Tir.TDVariant` / `TDRecord` do not record the parameter order, so the
printer could replace them by the type's arguments only when there was exactly one. With two
or more, the field went to `march_show_dyn`, which prints `2.0` as `2`.

**Fix.** Lowering records every declared type's parameter list in a side table
(`Lower_types.type_params`, filled by `lower_type_def`, next to the existing
`record_type_params`), and `show_fn` substitutes by it when the argument count matches. The
TIR type definitions are unchanged, so nothing else moved.

**Test.** `test_js_test_runner_gaps` (`test/test_codegen.ml`) prints a two-parameter variant
(also nested) and a two-parameter record, and requires the JS output to equal native's. It
fails without the fix.
