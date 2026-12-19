# `[P2]` `Stats.quantile(_, _, ClosestObservation)` picks the wrong observation (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

```
Stats.quantile([1.0, 2.0, 3.0, 4.0], 0.5, Stats.ClosestObservation)        -- 3., expected 2.
Stats.quantile([1.0, 2.0, 3.0, 4.0, 5.0], 0.5, Stats.ClosestObservation)   -- 3., expected 2.
```

The module says the method is Hyndman-Fan type 3 (R `type = 3`, numpy `closest_observation`).
Against an exact-rational reference, 70 of 260 random cases were wrong for this method and
none for the other eight.

Cause: `stdlib/stats.march:304-309` rounds `n*q - 0.5` half-to-even and uses it as a 0-based
index; type 3 is `round_half_to_even(n*q) - 1` (clamped at 0).

## Fixed (2026-12-19)

`quantile_closest_obs` now uses `round_half_to_even(n * q) - 1`, clamped to the list, as
the 0-based index. The old test "quantile ClosestObservation (Type 3) at median" expected
3.0 for 1..5 at 0.5; R's `quantile(1:5, 0.5, type = 3)` is 2, so the test now expects 2.0.
New tests: 2.0 for 1..4 at 0.5, and the minimum and maximum at q = 0 and q = 1.
