# `[P3]` `Uri.parse` reads a scheme only before `://` (2026-12-22)

Found while testing `Uri.merge` against every RFC 3986 section 5.4 example
(`specs/progress/2026-12-19-uri-to-string-round-trips.md`). `mailto:a@b`, `urn:isbn:1` and `g:h` parse
as a relative path with no scheme, so against the base `http://a/b/c/d;p?q`:

| reference | `Uri.merge` | RFC 3986 |
|---|---|---|
| `g:h` | `http://a/b/c/g:h` | `g:h` |
| `http:g` | `http://a/b/c/http:g` | `http:g` (strict) |

`Uri.scheme(Uri.parse("mailto:a@b"))` is `""`.

`URI` has no way to say "a scheme and no authority": `to_string` writes `://` after every scheme. That
needs a host that can be absent (`host : Option(String)`), another breaking change to the
constructor, so it needs a decision. Section 3.1's scheme grammar (a letter, then letters, digits,
`+`, `-`, `.`) would come with it: today any text without `/`, `?` or `#` before `://` is a scheme.
