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
