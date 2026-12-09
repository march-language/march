# Upgraded WebSockets run on green threads (2026-12-08)

## Symptom

Every upgraded WebSocket got a detached OS thread for its whole life. On macOS a
server stopped at 9187 concurrent WebSockets (`kern.num_taskthreads` 9216; the
101 of the next upgrade was never sent) at ~87-140 KB RSS per connection, and a
panicking handler exited the whole process. In pool mode the handler ran inline on
the pool worker instead, which held that worker (and its OS thread) for the
connection's life; in sequential mode it blocked the accept loop.

## Fix

- `march_ws_spawn_handler` (`runtime/march_http_evloop.c`) runs the handler
  (send 101, run the closure, `march_ws_sock_done`, `march_ws_tls_teardown`) on a
  green thread with `march_sched_spawn`. Both the event loop's handoff and the
  pool/sequential upgrade in `connection_thread` use it; the pool worker hands the
  fd and TLS session over and goes back to the pool. The fd stays non-blocking:
  every WebSocket read and write already parks on EAGAIN (`march_sched_wait_fd`).
  `march_sched_spawn` is safe from a non-scheduler thread (it pushes onto the
  global run queue under its mutex and gives the proc the schedulers' signal
  mask), so no new spawn primitive was needed.
- No `march_rc_set_thread_concurrent` on the green path: scheduler threads already
  take the atomic path for "local" refcounts.
- A handler panic on the green path is caught with the proc's `crash_jmp` (as for
  a supervised actor): the connection is closed, a line goes to stderr, the
  server carries on. The isolation has limits:
  - A catcher inside the handler (`try_call`, `try_finally`) still gets the panic
    first. Catchers are per green thread since "Give each thread its own panic
    catchers" (cherry-picked onto this branch), so another thread's `try_finally`
    no longer intercepts it; before that, any green thread inside a catcher made
    the panic land on the wrong stack. Under the `--test` harness
    (`march_test_in_test`, still process-global) the harness's catcher wins.
  - The longjmp skips the handler's releases: what it held leaks.
  - March code sees no Close frame and nothing runs after the handler: cleanup a
    framework does when the handler returns (Bastion's WebSocket connection-limit
    release, presence leave) does not happen for a panicked handler. Frameworks
    that need it must catch inside the handler.
  - A panic in a task the handler spawned, or on the OS-thread path
    (`MARCH_WS_OS_THREADS=1`), still exits the process.
- Live green handlers are listed; when the server stops, `march_ws_wake_all`
  shuts their sockets down so they return (non-daemon green threads would
  otherwise keep a stopped server's process alive until every client left).
- `march_sched_wait_fd`'s waiters are indexed by fd (`g_fdwait_tab`) instead of
  one global list: with a parked green thread per socket, every event,
  registration and removal walked the whole list, so N wake-ups cost O(N^2) under
  one mutex (6000 WebSockets took 19 s to echo one frame each, 12000 timed out).
- `march_sched_wait_fd` arms the UNION of the directions its waiters on an fd
  want (on registration, removal, and after an epoll one-shot event woke one
  direction). With green WebSocket handlers a reader and a writer can park on
  one socket; epoll keeps one event set per fd, and arming only the newest
  direction (EPOLL_CTL_MOD) dropped the other waiter until something else
  happened on the socket. kqueue's filters are separate. Pinned by
  `test_scheduler_fdwait` case 9 (fails on Linux before the fix).
- `MARCH_WS_OS_THREADS=1` keeps the old behaviour (OS thread on the event loop,
  inline on the pool worker).

## Test

`bash test/test_ws_many.sh 12000`: 12000 concurrent WebSockets echo one frame each
at 35 KB RSS per connection on macOS (event loop; 38 KB in pool mode; 19 KB on
Linux), and a handler that panics leaves 100 other connections and the server
running, its own connection closed.
`MARCH_WS_OS_THREADS=1 bash test/test_ws_many.sh 2000` checks the old path.
