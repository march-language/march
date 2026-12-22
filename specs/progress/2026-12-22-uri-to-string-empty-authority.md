# `Uri.to_string` keeps an empty authority's `//` (2026-12-22)

First half of `specs/todos/2026-12-19-uri-to-string-round-trips.md`; the empty `?` / `#` half stays
open there.

`Uri.parse("////")` has an empty host and the path `//`. `to_string` printed only the path, and `//`
reads back as an empty authority with no path. Longer paths lost more: `////evil.com/x` printed
`//evil.com/x`, whose first segment is then the host. `//:80/x` (empty host, port 80) printed
`:80/x`, a relative path.

RFC 3986 section 3.3: a path may start with `//` only after an authority. `to_string` now writes
`//` for a scheme-less reference with a port or with such a path, as well as with a host.

Tests: two in `test/stdlib/test_uri.march`, and a property in `test/stdlib/test_fuzz_text.march`
(`parse(to_string(u))` equals `u` for `u = parse(s)`, any `s` built from URI delimiters), which
failed on the second run before the fix.
