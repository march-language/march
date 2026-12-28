# HTTP/3: Alt-Svc, the HTTP/2 cases, h3spec

Plan: `specs/plans/2026-12-28-quic-slice6-http3.md`, part 3. Open: a browser on a public host.

- **Alt-Svc.** Once the UDP socket is open, answers over HTTP/1.1 and HTTP/2 on the server's own port carry
  `Alt-Svc: h3=":PORT"` (`alt_svc_for`, `runtime/march_http_evloop.c`). Extra listeners do not: they have other ports
  and plugs, and HTTP/3 has the server's. A handler that sets `alt-svc` itself decides instead. The event loop's own
  400, 408 and 500 answers do not carry it. There is no `ma`, so a browser remembers it for a day (RFC 7838).
- **The HTTP/2 end-to-end cases over HTTP/3**: `same`, `swap` and `stop` in `test/h3/client.py`. New there: headers
  each way, static files and compression, a batch of 32 behind a slow handler, a client that leaves, open connections
  across a renewed certificate, a request after GOAWAY, and a stop that a client taking nothing does not hold up.
- **h3spec**, pinned at 0.1.13: `scripts/h3spec.sh`, in CI's `quic-march` job. All 49 cases pass, with no exceptions.
  Its 0-RTT case checks nothing, because the server offers no 0-RTT.

What they found:

- **A client that sends no QUIC transport parameters** got `TRANSPORT_PARAMETER_ERROR`. RFC 9001, 8.2 wants the TLS alert
  `missing_extension`. `mq_client_hello` sends it, for `Quic` servers too.
- **Every `Compress` encode and decode leaked its input** in a compiled program, whatever the protocol. The codecs were in
  neither list that says a builtin only reads its arguments (`Borrow.extern_borrow_table`, `Defun.builtin_names`).
  Guard: `test/native/builtin_borrow_leak_probe.march`.

By hand, Linux x86-64, on loopback: Chromium 159 loads two pages over HTTP/2 and the next four over HTTP/3, through
Alt-Svc. On an extra listener, which sends none, it stays on HTTP/2. Chromium uses HTTP/3 only with a certificate from
a public authority; `--origin-to-force-quic-on=localhost:1` lifts that for the host name, and as it names another port, the
server's port still needs Alt-Svc.

Not tried: macOS, `--static`, a real network.
