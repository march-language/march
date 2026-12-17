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
