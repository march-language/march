# `[P3]` Test that YAML's `.inf`, `-.inf` and `.nan` round-trip (2026-12-19)

`Yaml.to_string` writes `YFloat` infinities and NaN as `.inf`, `-.inf` and `.nan` (stdlib fuzz
plan Task 13, PR #1572), but on that branch `Yaml.parse` still reads them as `YStr`: the
`coerce_scalar` change that recognises them is Task 2 of
`specs/plans/2026-12-17-stdlib-fuzz-bugs-plan.md`, in PR #1573 (branch `claude/stdlib-fuzz-pr4`).
So the round-trip property in `test/stdlib/test_yaml.march` ("finite floats round-trip through
to_string and parse") covers finite values and `-0.0` only.

Once PR #1573 has merged: add `float_nan()`, `float_infinity()` and `float_neg_infinity()` to
that test's `specials`, make `float_round_trips` compare NaN with `float_is_nan` (as the TOML
test does), drop the comment above the test, and move this file to `specs/progress/`.

## Done (2026-12-19)

Done in PR #1572 itself rather than after #1573: `coerce_scalar` there reads the core-schema
spellings of infinity and NaN, and the YAML round-trip property and exact-text tests include
NaN and both infinities. See
`specs/progress/2026-12-17-toml-yaml-float-to-string-does-not-round-trip.md`.
