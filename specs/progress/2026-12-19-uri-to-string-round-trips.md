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

## Fixed (2026-12-22): option 1, approved by the owner

`type URI = URI(String, String, Option(Int), String, Option(String), Option(String))`. `None` is
no `?` or `#`; `Some("")` is one with nothing after it.

Public signatures that changed:

- the constructor `URI`: fields 5 (query) and 6 (fragment), `String` to `Option(String)`;
- `Uri.query : URI -> Option(String)`, was `String`;
- `Uri.fragment : URI -> Option(String)`, was `String`.

The accessors return the field, like `Uri.port` and `Http.query`; one that turned `None` into `""`
would hide the difference again. `parse`, `to_string`, `merge` and `merge_strict` keep their
signatures. `encode_query` and `decode_query` work on query text and did not change. `Uri` has no
setters. `parse` returns a `URI`, not a `Result`, as before.

- `to_string` writes `?` / `#` exactly for `Some`. The string that was parsed comes back except for
  a port's leading zeros and an empty authority the path does not need (`///a` is `/a`).
- `merge` asks whether the reference's query is defined (RFC 3986 section 5.2.2): `?` against
  `http://a/b?q` gives `http://a/b?`.
- `merge` also asks whether an authority is defined instead of whether the host is non-empty.
  `x` against `file://` gave `file://x`, which makes `x` the host, and is now `file:///x`; the
  reference `//:80/x` lost its port.
- `http_serialize_request` dropped the `?` of `Some("")` in the runtime and in the interpreter, so
  `Http.get("http://h/p?")` sent `/p`. Both now send `/p?`. `forge`'s registry client too.

No machine fix: `""` in old code may mean `None` or `Some("")`. Every use of the two fields or
accessors as a `String` is a `type_mismatch` naming `Option(String)`, except in a `${...}`
interpolation, which prints `Some(...)`.

Tests: `test/stdlib/test_uri.march` (empty and absent, RFC 3986 section 5.4.1 and 5.4.2 examples),
a property in `test_fuzz_text.march` (`to_string(parse(s)) == s` and back), and `emptyq` / `noq` in
`test_codegen`'s `test_http_serialize_injection_parity`.

Not covered: the section 5.4 examples `g:h` and `http:g`. `Uri.parse` reads a scheme only before
`://`: `specs/todos/2026-12-22-uri-scheme-without-authority.md`.
