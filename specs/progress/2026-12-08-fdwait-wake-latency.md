# Socket waits are woken when the fd fires, not on the next quantum (2026-12-08)

## Symptom

A depot query against a local Postgres took ~12.4 ms (pgbench: ~0.13 ms for the same
statement). Each query cost about 2 ms per backend message received, whether the
statement was prepared or not; a `sample` of the client showed every scheduler thread
idle in `pthread_cond_wait` and the query's green thread parked in
`march_sched_wait_fd` under `march_tcp_recv_exact`.

## Cause

Two things, both in `march_sched_wait_fd`'s parking path:

1. It always registered and parked before the caller's `recv()`, even when the bytes
   were already in the socket buffer. `march_tcp_recv_exact` waits before every read,
   and depot reads each message with two `recv_exact` calls (header, payload), so the
   five messages after the first all paid a park for data that had already arrived.
2. The only thing that drained the poller (`fdwait_service`) was the preempt daemon,
   once per `MARCH_QUANTUM_US` (1 ms). A parked waiter therefore woke on the next tick
   after its fd fired: 0-1 ms per park. The idle-wake work (`idle_wake`) made a run-queue
   push wake an idle scheduler at once, but a socket wakeup never got that far until the
   daemon's tick.

## Fix

- `march_sched_wait_fd` first does one zero-timeout `poll()` on the fd (after the
  cancellation check) and returns `MARCH_FDWAIT_READY` when it is already readable or
  writable; an error or hangup counts as ready, as before, since the caller's syscall
  reports it.
- `fdwait_open` starts one detached poller thread (all signals blocked) that blocks in
  `kevent`/`epoll_wait` on the fdwait fd with no timeout and runs the same drain
  (`fdwait_service_ex(1)`), so a waiter is woken as soon as its fd fires. The daemon's
  zero-timeout drain stays as a backstop (it also covers a failed `pthread_create`).
  Both drain the same one-shot registrations under `g_fdwait_mu`, so an event is
  delivered once.

## Test

`test/test_scheduler_fdwait.c` case 8: 200 ping-pong round trips over a socketpair
between two green threads on one scheduler must finish in under 100 ms. Before: 546 ms
(every hop waited for a tick). After: 57 ms on an M3 Max.

## Measured

Depot (path dep) point query on loopback, Postgres 18, one connection, median of runs:
12,400 µs → 172 µs (unnamed statement), 150 µs with depot's per-connection
prepared-statement cache.

## Left

Each wakeup is still two thread handoffs (poller thread → idle scheduler), about
60-70 µs per hop on macOS. Letting an idle scheduler block on the fdwait fd itself
would remove one.
