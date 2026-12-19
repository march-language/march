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

## Fixed (2026-12-19): IPv6 hosts and ports

`Uri.parse` splits the authority with `split_host_port`. A host starting with `[` runs through
its `]`, and only then may `:port` follow, so `http://[::1]:8080/x` has host `[::1]` and port
8080, and `to_string` gives it back. A port is 1 to 5 ASCII digits (bytes 48-57) and at most
65535, checked by `parse_port` byte by byte rather than with `string_to_int`, so `-80`, `+80`,
`70000` and `008080` are not ports. This avoids depending on the stricter `string_to_int`
grammar (plan Task 2), which is in a separate PR. Anything that is not a valid port keeps the
old fallback: the whole authority is the host and the port is `None`.

The third bullet (`////` and the dropped empty `?` / `#` in `to_string`) was outside the plan's
Task 17 and is still open: `specs/todos/2026-12-19-uri-to-string-round-trips.md`.

Tests: `test/stdlib/test_uri.march`, describe "authority: IPv6 hosts and ports".
