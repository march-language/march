# `[P3]` `Uri` cannot tell an empty `?` / `#` from none (2026-12-19)

Split out of `specs/progress/2026-12-17-uri-parse-ipv6-and-negative-port.md`. The `////` half of
this todo is fixed: `specs/progress/2026-12-22-uri-to-string-empty-authority.md`.

`URI` stores the query and the fragment as strings, `""` for none, so:

- `Uri.to_string(Uri.parse("http://h/p?"))` is `http://h/p`. RFC 3986 section 6.2.3 says the two are
  not equivalent in general.
- `Uri.merge(base, Uri.parse("?"))` keeps the base's query; section 5.2.2 asks whether the query is
  *defined*, so the target should have an empty one.

`Uri.parse(Uri.to_string(u))` still equals `u` for any parsed `u`: the loss is in `parse`. The
`to_string` doc says so.

## Needs a decision: every full fix breaks the public type

`URI(scheme, host, port, path, query, fragment)` is a public constructor that code builds and
matches with all six fields (`forge/tasks/forge_registry.march` does), so nothing can be added to it
quietly.

1. **`query : Option(String)`, `fragment : Option(String)` in `URI`.** Says what it means, and
   `None` / `Some("")` matches how `port` already works. Every builder and every match on those two
   fields must change; the compiler finds them all. `Uri.query(u)` and `Uri.fragment(u)` can keep
   returning `""` for none, with new accessors for the `Option`, so code using accessors is
   unaffected.
2. **Two `Bool` fields.** Breaks the same code by arity and allows contradictory values (a flag that
   says "none" beside a non-empty string).
3. **Keep the type and leave it documented.** Costs nothing; `?` and `#` with nothing after them stay
   normalised away.

Not workable without a break: storing the `?` or `#` in the string for the empty case only.
`Uri.query` and `decode_query` callers would see a `"?"` that was never a query.

Recommended: 1, in a release that already breaks stdlib types, with an upgrade note; 3 until then.
