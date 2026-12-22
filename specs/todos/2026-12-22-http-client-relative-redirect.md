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
