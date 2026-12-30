`[P3]` QUIC layer: `stdlib/quic.march`, then HTTP/3 in `HttpServer`

March has UDP sockets and an HTTP/2 server but no QUIC. The plan is
`specs/plans/2026-12-22-quic-layer-plan.md` (ngtcp2 is chosen; the rest awaits the
owner's review), with slice 1 in steps in `specs/plans/2026-12-22-quic-slice1-ngtcp2.md`:
vendored ngtcp2 over OpenSSL 3.5 or later, an engine that does no I/O, a `Quic`
module for March programs, and HTTP/3 on the event-loop server.

Slice 1 (ngtcp2 vendored and tested) is done:
`specs/progress/2026-12-22-quic-ngtcp2-vendored.md`. So is slice 2 (the engine):
`specs/progress/2026-12-23-quic-engine.md`. And slice 3 (the `Quic` module):
`specs/progress/2026-12-27-quic-stdlib-module.md`; it has not been tried with `--static` or on macOS.
Slice 5 (a conn's address, scheme and version live on its handle, not in tables keyed by
descriptor): `specs/progress/2026-12-27-conn-metadata-on-handle.md`.

Slice 6 (HTTP/3) has begun: `specs/plans/2026-12-28-quic-slice6-http3.md`. Its first part, the protocol
engine, is done: `specs/progress/2026-12-28-h3-connection-engine.md`. So is the second, `HttpServer.http3()`:
`specs/progress/2026-12-28-http3-hosting.md`. And the third, except for its last check, a browser on a public host
(forgepm, later): `specs/progress/2026-12-28-http3-alt-svc.md`.

HTTP/3 is QUIC's first use (owner, 2026-12-27), so slice 6 came before slice 4 (several threads for a port, and larger
batches for the kernel), which is done for HTTP/3: `specs/progress/2026-12-29-quic-shards-and-speed.md`.

Left:

- the browser on a public host, which ends slice 6;
- more than one shard for `Quic`: its server has one driver, so one core does all its transport work.

Done when slices 1 to 6 of the plan have landed. Slice 7 is Bastion's.
