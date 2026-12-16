# HTTP event loops no longer contend on shared counters (2026-12-16)

A trivial handler behind a Bastion router cost 5.7 us of CPU per request on one
core and 15.0 us on eight (Linux/arm64, one event loop per core). Nothing in
the handler is shared; the runtime and the route table were. Every request on
every core wrote:

| What | Where | Now |
|---|---|---|
| Refcounts of the pipeline closure, the route table and string literals | compiled retains and releases | immortal cells, never written |
| `g_registry_mu`, twice | `registry_add` / `registry_remove` | one chunk of pids per loop host; the mutex is taken once per 512 procs |
| `g_retire_mu` and `g_epoch` | `march_reclaim_retire` | one retire list per thread; `g_epoch` moves once per 32 retires |
| `g_hcr_log_mu` | `march_hcr_prune_migration_pins`, every reap | skipped while no deploy holds a migration pin |
| The epoch pin word, CAS twice | `march_epoch_pin` / `unpin` | a host keeps its dead procs' pins for its next spawns |
| `g_live_procs`, `g_live_nondaemon`, twice each | spawn and reap | kept by the host the same way |
| `g_next_pid`, `g_sched_activity`, four stat counters | spawn and reap | per host; only while something scans; per thread |

## Immortal pipeline

Releases already skipped an immortal cell (`rc >= MARCH_RC_IMMORTAL`). Retains
did not, so every use of a string literal still wrote its count.
`march_incrc`, `march_incrc_local` and their inline twin
(`lib/tir/llvm_rc_inline.ml`) now skip it too.

`march_http_server_listen` then makes the pipeline immortal with
`march_immortalize_closure`. The problem there is finding what a closure owns:
a slot may hold a raw integer that looks like a pointer
(`docs/value-representation.md`), so a generic walk is unsafe. The closure's own
compiled release visits exactly its children with their static types, so the
pass runs that release with the thread's releases switched to marking: each one
marks its cell and reports "last reference", and nothing is freed. It runs on a
short-lived thread of its own, because a release has preemption points and a
green thread that switched there would leave the flag set for another one.

Cells with work to do at their last release (resources, handles, tasks, timer
and cancel tokens) stay counted. Where a release is shallow, the children stay
counted too. Both are only slower, never wrong.

The marked values are not freed when the server stops.

## Host credit

The shared counts can only read high because of what a host keeps, never low.
`march_sched_host_close` gives the live counts back, which shutdown waits for.
`march_epoch_advance` calls `march_sched_hosts_drop_pins`, so no host keeps an
old code version alive; the store/load pair that makes this race-free is
described at `host_pin_put`. `march_sched_stat(0)` subtracts the credit.

## Reclamation

Registry walkers used to rely on `registry_remove` taking the mutex. It no
longer does, so they also enter a reclaim critical section, as
`march_sched_find`'s callers always had to.

A retire list is stamped in batches ("sealed") under its slot's mutex. Each
unlink still happens-before the `g_epoch` increment whose old value stamps it,
which is what the argument at the top of `march_reclaim.c` needs.

## Measured

A routed `GET` with a tiny response, 256 keep-alive connections, server CPU
per request, Linux/arm64 containers on an Apple laptop:

| Event loops | Before | After |
|---|---|---|
| 8 on 8 cores | 14.98, 15.01 us | 7.32, 7.53 us |
| default count on 8 cores | 13.32, 13.50 us | 7.44, 7.87 us |
| 1 on 1 core | 5.63, 5.82 us | 5.34, 6.34 us |
| default count on 1 core | 6.36, 6.59 us | 6.45, 7.14 us |

These are two runs of each, alternating, with other work on the machine. The
8-core gain is far outside the spread; the 1-core rows show no measurable
change. Throughput at 8 cores went from 456k to 983k requests/s with one loop
per core, but the client was then using about 5.6 of its 6 cores, so that is
not a clean ceiling. p99 at 8 cores rose (1.09-1.63 ms to 1.60-1.85 ms with one
loop per core, 1.42-1.68 ms to about 3.2 ms by default). A saturated client
would do that, but it has not been checked at a lower load.

The retain's extra test on ordinary single-threaded code: `tree_transform`
+0.4% (best of 15). `binary_trees` and `list_ops` run for 20-40 ms, too short
to separate from noise (+3.7% and -16.5%).

## Tests

- `test/test_immortal_closure.c`: marking through every release primitive, a
  resource that stays counted, concurrent holders, and that releases free
  normally once the pass is over.
- `test/test_scheduler_host.c`, case 8: the live count, the pid total, the
  registry's size and the epoch pins as seen from outside while a host keeps
  credit, across an epoch advance and a close. It also closed a socket that a
  writer on another thread could still be using; ThreadSanitizer reported that
  once the global locks stopped hiding it.
- `test/test_codegen.ml`, `rc_inline`: the inline retain tests for an immortal
  cell before it writes.

ThreadSanitizer on a compiled server under `wrk` sometimes dies in its own
`DoReset` (a green stack's growth fault lands inside the sanitizer). The runtime
before this change does the same: 5 of 22 runs.
