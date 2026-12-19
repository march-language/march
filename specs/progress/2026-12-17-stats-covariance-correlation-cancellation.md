# `[P2]` `Stats.covariance` / `correlation` / `linear_regression` lose all precision on shifted data (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

With `xs = [1000000001.0, 1000000002.0, 1000000003.0]`, `ys = [1.0, 2.0, 3.0]`:

- `Stats.variance(xs)` is 1 (correct) but `Stats.covariance(xs, xs)` is 0.
- `Stats.correlation(xs, ys)` panics "zero standard deviation" (r is 1).
- `Stats.linear_regression(xs, ys)` panics "xs have zero variance".

`Stats.correlation([0.1, 0.7], [0.3, 0.9]) > 1.0` is true, so `Math.acos` of it is NaN; the
doc promises a value in [-1, 1].

Cause: raw sum-of-products formulas (`stdlib/stats.march`, around lines 651, 691-694, 734-737).
Centre on the means first, as `variance` (Welford) already does, and clamp `correlation`.

## Fixed (2026-12-19)

`covariance`, `correlation` and `linear_regression` now share a private `co_moments(xs, ys)`
that runs Welford's update over both lists at once and returns (mean x, mean y, Sxx, Syy,
Sxy). Each step centres on the running means, so shifted data keeps its precision, and on a
constant list every delta is exactly 0.0, so `correlation([0.1, 0.1, 0.1], ...)` still panics
"zero standard deviation" and `linear_regression` still panics "xs have zero variance".
`correlation` is `Sxy / sqrt(Sxx * Syy)` clamped to [-1, 1] (one square root, so the
doctest `== -1.0` stays exact). Tests in `test/stdlib/test_stats.march` ("precision on
shifted data"): the todo's `xs` / `ys` give covariance 1, correlation 1 and the line
(1, -1e9); `correlation([0.1, 0.7], [0.3, 0.9]) <= 1.0`; both constant-list panics. The
shifted-data and clamp tests failed before the fix; all pass interpreted and compiled.
