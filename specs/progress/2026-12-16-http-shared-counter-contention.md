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

## One loop per usable CPU

The event-loop server started one loop per CPU of the machine
(`_SC_NPROCESSORS_ONLN`), so a container held to 4 of 14 CPUs ran 14 loops on
4. That was already slow at the tail, and removing the contention made it
worse. It now uses `march_sched_usable_cpus()`, as the scheduler does, which
respects CPU pinning and cgroup quotas. `MARCH_HTTP_EVLOOP_THREADS` still
overrides it.

## Measured

A routed `GET` with a tiny response, 256 keep-alive connections, Linux/arm64
containers on a 14-CPU Apple laptop that was busy with other work. Builds
alternate within a run; treat absolute numbers as approximate.

Server CPU per request, one loop per core, median of 5 rounds (range):

| Cores | Before | After |
|---|---|---|
| 4 | 12.00 us (11.64-12.26) | 7.62 us (7.35-7.78) |
| 8 | 14.96 us (14.56-15.77) | 7.33 us (7.26-7.67) |

One core showed no measurable change (5.63 and 5.82 us before, 5.34 and 6.34
after).

p99 at full load, default thread count, median of 6 rounds:

| Cores | Before | Contention fix only | With one loop per usable CPU |
|---|---|---|---|
| 4 | 4.69 ms | 13.10 ms | 1.85 ms |
| 8 | 4.91 ms | 5.92 ms | 6.19 ms |

At 8 cores the rounds overlap too much to separate the builds. With the thread
count set to the core count by hand, p99 at 4 cores went from 1.15 to 0.71 ms.

`wrk` times requests with `gettimeofday`. When the container VM's clock stepped
back a few milliseconds it counted almost every request in flight as a timeout
(a 5 ms step injected into it does the same against Axum). Run it with a
monotonic `gettimeofday` preloaded before believing a timeout: 250 s of load
that way had none.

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
- `test/test_http_native.ml`: a server pinned to one CPU starts one loop
  (Linux; it started one per machine CPU before).
- `test/test_codegen.ml`, `rc_inline`: the inline retain tests for an immortal
  cell before it writes.

ThreadSanitizer on a compiled server under `wrk` sometimes dies in its own
`DoReset` (a green stack's growth fault lands inside the sanitizer). The runtime
before this change does the same: 5 of 22 runs.
