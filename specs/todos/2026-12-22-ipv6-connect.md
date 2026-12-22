# `[P3]` Client sockets connect over IPv4 only (2026-12-22)

`march_tcp_connect` (`runtime/march_http.c`) and the interpreter's `tcp_connect` /
`tcp_connect_timeout` (`lib/eval/eval_builtins.ml`) ask `getaddrinfo` for `AF_INET` only, and
`stdlib/dns.march` returns IPv4 addresses only for that reason. `Http.parse_url` reads
`http://[::1]:8080/` since `specs/progress/2026-12-22-http-client-relative-redirect.md`, but
`HttpTransport` then fails with `ConnectionRefused`.

To do: `AF_UNSPEC` and trying each address in turn (a dual-stack host whose IPv6 route is down must
still connect); strip the brackets from the host before the lookup and the TLS name check, which
for an address is `X509_VERIFY_PARAM_set1_ip_asc`, not `SSL_set1_host`; keep the brackets in the
`Host` header; `Dns` answers with IPv6 addresses; the listening side.
