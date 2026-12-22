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

## Fixed (2026-12-22): the host is an `Option`, approved by the owner

`type URI = URI(String, Option(String), Option(Int), String, Option(String), Option(String))`, and
`Uri.host : URI -> Option(String)`. `None` is no authority; `Some("")` is an empty one. The scheme stays
a `String`, `""` for none: an empty scheme cannot be written, so there is nothing to tell apart.

- **Parsing.** The scheme is section 3.1's grammar up to the first `:`. Only `//` after it, or at the
  start, introduces an authority.
- **Printing.** `parse` and `to_string` undo each other for every string, except a port's leading
  zeros. The "empty authority" exception (`///a` printed `/a`) is gone.
- **`merge`.** An authority is defined when the host is `Some`. All RFC 3986 section 5.4 examples
  pass, `g:h` and the strict `http:g` included.

**Values that no string gives.** The constructor is public, so a `URI` can be built that has no
written form. `to_string` never lets a path become a host or a scheme:

| built | printed | why |
|---|---|---|
| no scheme, no host, path `a:b` | `./a:b` | section 4.2 |
| no host, path `//x` | `/.//x` (`s:/.//x`) | section 3.3 forbids `//x` here; `/.` is dropped when resolved |
| host `h`, path `x` | `//h/x` | `//hx` would be another host |
| a port and no host | panics: "a port needs a host" | nothing it could print reads back as a port |

User information is not a separate field: `u:p@h` is the host, as before. `1a:b` and other text that is
not a scheme prints as it is, though section 4.2 asks for `./`: it reads back the same, and `parse`
accepts it.

**Reads differently now.** `localhost:8080/x` and `example.com:80` have a scheme and no host.
`my_app://x` (an underscore is not in the grammar) and `1a://x` have no scheme. In this repo only
`forge/tasks/forge_registry.march` parses addresses with `Uri`, and its URLs are absolute.

**A missing or empty host is an error, never the same host.**

- `HttpClient` redirects: `///x`, `//`, `//:443/x`, `https:x` and `https:/x` are refused as malformed.
  `///x` was followed on the same host. `hc_same_origin` is false when the request has no host.
- The host scope check answers `OutOfScope("")`.
- `HttpTransport` answers `Refused("the request has no host")` before connecting; the empty name
  went to the resolver.
- `forge`'s registry client refuses a URL without a host, and one that is not `http` or `https`
  (anything but `http` was sent over TLS).

Tests: `test_uri.march`, the round-trip property in `test_fuzz_text.march`, `test_http_client.march`
and `forge/tasks/test_registry.march`.
