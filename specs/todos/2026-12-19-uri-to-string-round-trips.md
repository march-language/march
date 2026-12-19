# `[P3]` `Uri.to_string` does not round-trip `////` or an empty `?` / `#` (2026-12-19)

Split out of `specs/progress/2026-12-17-uri-parse-ipv6-and-negative-port.md`, whose IPv6 and
port findings were fixed by the stdlib fuzz plan's Task 17. These were the remaining bullet,
found by the 2026-12-17 fuzzing pass and reproduced once:

- `Uri.parse("////")` gives path `//`, and `Uri.parse(Uri.to_string(that))` reads differently.
- A trailing empty `?` or `#` is dropped by `to_string` (`http://h/p?` prints `http://h/p`),
  because `URI` stores the query and fragment as strings and cannot tell an empty one from
  none.

The second needs a representation change (an `Option` or a flag), so decide that first.
