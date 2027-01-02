# `Socket.connect_unix(path)`

2027-01-01. A client for Unix-domain sockets, which March did not have. `forge observe`, `status`, `top`, `diagnose` and the hot
deploy all talk to a node over one (`specs/plans/2026-12-30-forge-in-march-plan.md`, phases 6 and 7).

The builtin is `unix_connect` (`march_unix_connect` in `runtime/march_http.c`). It gives a descriptor, and everything else
(`write`, `recv`, `close`, the handle's rules) is what a TCP `Socket` has. There is no way to listen yet.

**Capability.** It needs `IO.NetConnect`: a local socket can lead to anything, Docker's for one. A limit to hosts never admits
it. `Authority` takes the text before the last `:` of a target for its host, so the target `unix:/tmp/x.example.com:80` would
have passed under `*.example.com`. The target is `unix:[<path>]:0`: its last `:` is never the path's, so the host is
`unix:[<path>]`, which no limit can name. `DenialLaws.socket_connect_unix_denial` proves that a refused check opens nothing.

**Paths.** An empty path, one with a NUL byte and one longer than `sun_path` are errors. Cut short, such a path could name
another socket.

Test: `test_connect_unix` in `test/test_codegen.ml`, interpreted and compiled, and under a grant limited to hosts. The path of
one of its sockets is the trap above.
