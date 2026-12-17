# `session_node`, `net_kernel` and `socket` check clean on their own, and are pinned (2026-12-16)

From `specs/todos/2026-09-18-cluster-node-service-follow-ups.md` ("Stdlib type errors hidden
by the diagnostic filter"; `swim_driver` stays open there, with the cause).

`march --check` on a stdlib module itself shows diagnostics a program that loads it never
sees. State on 2026-12-16, checked the way `test/dune` pins `cluster_node` (from `test/`,
`--check ../stdlib/<m>.march`, with z3 4.16.0):

| module | before | now |
|---|---|---|
| `session_node` | 3 `ambiguous_constructor` hints (the type errors of the report were fixed earlier) | clean |
| `net_kernel` | `cap_needs`: `unix_time_ms` without `needs IO.Clock` | clean |
| `socket` | already clean | clean |
| `swim_driver` | `overlapping_impl` (a typechecker false positive) | unchanged, see the todo |

Changes:
- `stdlib/session_node.march`: `Returned(...)` sent to an `Endpoint` is now
  `Endpoint.Returned(...)` (two places), and `Close(o)` sent to the offer worker is
  `OfferActor.Close(o)`. `Returned` is also a `ReplyResult` constructor and `Close` a
  `WsFrame` one; the checker picked the right one from the receiver, the hint is gone.
- `stdlib/net_kernel.march`: `mod NetKernel` declares `needs IO.Clock`
  (`recv_exact_until` reads the clock for its deadline).
- `test/dune`: `net_kernel_check.out` and `socket_check.out` are new, and the existing
  `session_node_check.out` rule (which kept only errors and warnings, so hints passed) now
  takes the whole output. Each is diffed against `empty.expected`: no output at all is the
  contract, as for `cluster_node`.

The pins need z3 on PATH: without it every `--check` prints the `solver_unavailable` warning
(true of the existing `cluster_node` pin too).
