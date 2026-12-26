# `test_fuzz_stats`: the shifted-covariance property could not hold

`test/stdlib/test_fuzz_stats.march`, "covariance survives a large shift and
correlation stays in [-1, 1]", failed in CI on a pull request that touches
only `forge/` (run 51832863231, `test (ubuntu-24.04, rest)`):

```
Smallest failing input: ps = [(-3.98171574278, 50.9099970853), (-4., -2.68645742878)]
Seed 1798229556
```

The test draws a new seed on every run (`seed: None`), so this was an
intermittent failure for every branch, not a regression.

## Cause

The property computes `want`, the covariance of the points, and requires
`Stats.covariance` of the same points with `x + 1e9` to be within
`tol = 1e-6 * (sqrt(sxx * syy) / (n - 1) + 1)` of it. But `x + 1e9` is not
the same data: floats at 1e9 are 1.2e-7 apart, so each shifted x is up to
6e-8 away from the true sum. The true covariance of the shifted points
differs from `want` by up to `1.2e-7 * sum|y - mean(y)| / (n - 1)`. With two
points 53 apart in y that is 6e-6, and `tol` there is 1.7e-6. No
implementation of `covariance` can pass.

## Fix

The shifted check allows that rounding on top of `tol`, with a factor of two
to spare (`shift_tol`). The unshifted check is unchanged.

The property still does its job. It exists to catch
`sum(xy)/n - mean(x)*mean(y)`, which at a shift of 1e9 is wrong by the order
of `(1e9)^2 * 2e-16`, about 200; `shift_tol` is at most about 1e-4 for the
values the generator draws.

Seed 1798229556 fails before the change and passes after; seeds 1, 2, 3, 42,
20261225, 999983 and 123456789 pass.
