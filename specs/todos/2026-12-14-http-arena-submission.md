`[P3]` Submit March and Bastion to the HTTP Arena benchmark

https://http-arena.com/ (repo `http-arena/HttpArena`). The plan is Part 2, track
2C, of `specs/plans/http2-http3-udp-plan.md`: a `march` entry (stdlib
`HttpServer`) submitted in phases, then a `bastion` entry. Everything an entry
uses must be in a released March or Bastion, and a scored profile an entry skips
counts as zero.

- Phase A needs no HTTP/2 and no new listener API: the HTTP/1.1 profiles on 8080
  and `json-tls` on 8081, plus the latency profiles. Blocked on P1, P3, P6, P7,
  P9, P11–P13 in `2026-12-14-http-server-arena-prerequisites.md` and a release.
- Phase A2 adds `connections-1m` once per-connection memory is measured.
- Phase B adds compression, static files and the four HTTP/2 profiles. Blocked on
  `2026-12-14-http2-server.md`, P2, P4, P5, P8 and a release.
- Phase C is the `bastion` entry with the database profiles. Blocked on
  `2026-12-14-bastion-http2-integration.md`.

Open: which Linux machine runs the Arena harness for local numbers. Keep the
entry's source under `bench/arena/` here and run Arena's `validate.sh` nightly.
