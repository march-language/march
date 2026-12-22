# `[P2]` `HttpClient` resolves a relative `Location` wrongly (2026-12-22)

Found by reading `handle_redirects_scoped` (`stdlib/http_client.march`) while changing `Uri`'s query
to an `Option`. A `Location` that is not an absolute `http(s)://` URL goes through
`Http.set_path(req, location)`, which replaces only the path, so for a request to
`http://h/a/b?page=2`:

| `Location` | requested | RFC 9110 section 10.2.2 (resolve as a reference) |
|---|---|---|
| `/x` | `/x?page=2` | `/x` |
| `/x?y=1` | `/x?y=1?page=2` | `/x?y=1` |
| `/x#top` | refused (`#` in the path) | `/x` |
| `c` | `c?page=2`, an invalid request line | `/a/c` |
| `//other.com/x` | `//other.com/x?page=2` on the old host | `http://other.com/x` |

Fix: build the current URL, resolve with `Uri.merge`, and send the result through the branch for
absolute locations, which already compares origins and drops credentials. The scope check
(`hc_redirect_target`) then sees the real target. Check `Http.host` for IPv6 first: `Http.parse_url`
does not read `[::1]`. Update the doc of `handle_redirects`, which says a relative location "replaces
only the path".

## Fixed (2026-12-22)

Reproduced against a local server, interpreted and compiled: every row was as in the table (the
last one sent `//other.com/x?page=2`, with the credential headers, to the first host). Also
`ftp://h/x`, `mailto:a@b`, `HTTP://h/x` (upper case) and `http://u:p@h/x` went out as the path of a
request to the first host.

`HttpClient.hc_redirect_request(req, code, location)` is the one place that turns a redirect into a
request. It resolves the location with `Uri.merge` against the request's URL and reads the result
with `Http.parse_url`, so a relative, a `//host` and an absolute location take the same path: the
origin comparison, the dropped credential headers and the scope check (`hc_redirect_target`) all see
the final target.

- **Credentials.** `Authorization`, `Cookie` and `Proxy-Authorization` are dropped when the host, port or
  scheme differs, so also on `//other.com/x`, another port, and https to http.
- **Refused**, before connecting, as `HttpTransportError(Refused("redirect refused: ..."))`: a scheme other
  than http or https, and a malformed URL (`http:x`, `http:///x`, a bad port, an unclosed `[`). There
  is no new `HttpError` constructor, so exhaustive matches still compile.
- **Fragment** dropped. The redirect limit counts as before; a loop ends in `TooManyRedirects(max)`.
- **Empty or blank `Location`**: the response is returned, as when there is none.

Behaviour that was wrong and changed with it:

- 304, 305 and 306 with a `Location` were followed. They are returned now: a 304 answers a conditional
  request, a 305 names a proxy (deprecated by RFC 9110 for security), 306 is unused.
- HEAD became GET after 300 to 303. It stays HEAD.
- When the body is dropped, so are the headers that describe it (`Content-*`, `Transfer-Encoding`). A
  user-set `Content-Length` went out on a GET with no body.
- A 3xx without a `Location` at the limit gave `TooManyRedirects`; the response is returned.

Kept, though RFC 9110 only licenses it for POST: PUT, PATCH and DELETE become GET after a 301 or 302.
Browsers keep the method there. Repeating a DELETE at a URL the server picked is the riskier
default, so this needs a decision, not a drive-by change.

`Http.parse_url` reads IPv6 literals (`http://[::1]:8080/x` has host `[::1]`, port 8080); it answered
`InvalidPort`. Connecting to one still fails: `specs/todos/2026-12-22-ipv6-connect.md`.

Tests: `test/native/http_redirect_resolves_location.march` (two live servers, compiled),
"HttpClient redirect target" in `test/stdlib/test_http_client.march`, and an IPv6 test in
`test_http.march`.
