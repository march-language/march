# `[P3]` `Uri.parse`: IPv6 literal with a port, negative port, and `to_string` round trips (2026-12-17)

Found by the 2026-12-17 stdlib fuzzing pass (property tests with `Check.all`, plus interpreter-vs-compiled differential runs). Reproduced in both modes unless stated.

Lower-confidence findings, each reproduced once:

- `Uri.parse("http://[::1]:8080/x")` gives host `"[::1]:8080"` and port `None`
  (`stdlib/uri.march:239-245` splits on the first `:`).
- `Uri.parse("http://h:-80/")` gives port `Some(-80)`.
- `////` parses to path `//`, and `to_string` of that re-parses differently; a trailing empty
  `?` or `#` is dropped by `to_string`.

All RFC 3986 section 5.4 merge examples pass except `g:h`, which is the documented
`://`-only scheme rule.
