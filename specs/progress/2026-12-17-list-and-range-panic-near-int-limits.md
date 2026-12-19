# `[P3]` `List` and `Range` functions panic near the Int limits (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass. Same interpreted and compiled: "attempt to
add/subtract with overflow". `max` and `min` below are `int_max_value()` and `int_min_value()`.

| Call | Expected | Cause |
|---|---|---|
| `List.nth_opt([10, 20, 30], min)` | `None` (documented for any negative index) | `stdlib/list.march:264` decrements without checking `n < 0` |
| `List.range(min, min + 2)` | `[min, min + 1]` | `list.march:91` counts down until `i < start` |
| `List.range_step(max - 5, max, 2)` | three elements | `list.march:130` computes `i + step` before testing the bound |
| `Range.to_list` of the same range | three elements | `stdlib/range.march:91`, same |
| `Range.contains(Range.new(-5, max), max - 1)` | `true` | `range.march:122` computes `n - start` |
| `Range.first(Range.new(-5, max))` | `Some(-5)` | `range.march:153`, through `size` |
| `Range.last(Range.new_step(0, max, max - 1))` | `Some(max - 1)` | `range.march:153` adds `step` before dividing |

`Range.size(Range.new(-5, max))` is not a bug: the answer does not fit in an Int.

## Fixed (2026-12-18)

- `List.nth_opt` returns `None` at once for a negative index. `List.range` returns `Nil`
  when `start >= stop` and otherwise stops after consing `start`.
- The stepping walks (`List.range_step`, `Range.to_list`, `Range.each`) stop after an
  element `i` when `i + step` would not fit (`Range.past_stop` / `Range.is_last_fit`).
- `Range.contains` compares `int_mod_euclid` remainders of `n` and `start` after the
  bounds check. `Range.is_empty` compares the bounds only; `first` uses it. `Range.last`
  is the step boundary nearest the stop, found from remainders.
- `Range.size` divides each bound by the step (`int_div_floor` / `int_mod_floor`) before
  subtracting, so it panics only when the size itself does not fit:
  `Range.size(Range.new_step(int_min_value(), int_max_value(), 4))` is `max / 2 + 1`.
  `Range.size(Range.new(-5, max))` still panics, as it must.
- Tests: `test/stdlib/test_list.march` ("range works at the Int limits", "range_step
  works up to the Int limits", "nth_opt returns None for any negative index") and
  `test/stdlib/test_range.march` (describe "the Int limits", with each row's
  negative-step mirror and a `Check.all` property that `contains`, `size`, `first`,
  `last` and `is_empty` agree with `to_list`).
