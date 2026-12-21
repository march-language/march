# HTTP/2: several jobs per connection, the body budget, the output cap, the timers

Plan: Part 2, track 2A of `specs/plans/http2-http3-udp-plan.md`, sequencing
steps 6 and 7. Open work: `specs/todos/2026-12-14-http2-server.md`. Builds on
step 5 (`2026-12-20-http2-protocol-switch.md`).

## What a user sees

One HTTP/2 connection runs its requests side by side. A handler that parks (a
database round trip, `sleep_ms`) holds up only its own stream: requests that
arrived with it and requests sent after it are answered as soon as their own
handlers finish. `idle_timeout` now applies only while no stream is open, and
PINGs no longer keep an idle connection alive.

## Several jobs per connection (step 6): `runtime/march_http_evloop.c`

- An HTTP/2 connection is never `busy`. Parked jobs are counted in
  `conn_state_t.h2_jobs`; the connection keeps reading and starting jobs.
- Each request in a job has a claim flag (`evloop_job_t.claim`). The job's
  green thread claims each request (0 → 1) before running it and stops at the
  first it cannot claim. When the loop sees a job park, `h2_take_back` claims
  every request not yet started (0 → 2) and moves them to a new job, which is
  started the same way, so a request runs exactly once and a parked one never
  holds up those behind it.
- A close (EOF, error, timeout) while jobs are out only sets `close_pending`
  and stops the connection's events; the fd stays open, so its number cannot
  be reused under the jobs' Conns. The last job back closes it.

## Budget, output cap, timers (step 7): `runtime/march_h2_conn.{c,h}`

- **Body budget.** The connection receive window starts at
  `max_request_bytes` and is the budget: body bytes kept are owed back only
  when their stream is gone (answered or reset). Bytes not kept (padding,
  frames for dropped streams) are credited at once. A WINDOW_UPDATE goes out
  once half the window is owed, or as soon as anything is owed while the
  window is under half. Bodies held at once beyond the budget are a
  FLOW_CONTROL_ERROR, as RFC 9113 requires.
- **Output cap.** `march_h2_conn_queued` counts unsent frames plus response
  DATA waiting on windows; with TLS records the loop still holds, at 4 MiB
  (`cfg.max_output`) the loop starts no job until it drains. Not yet
  configurable from March.
- **Timers.** `march_h2_conn_deadline` gives the next one; `march_h2_conn_tick`
  applies those due. Preface and first SETTINGS, and a header block left open:
  `header_timeout`, then GOAWAY. Each request body still arriving:
  `progress_timeout` from its last DATA, then RST_STREAM(CANCEL). Queued output
  that stops shrinking: `progress_timeout`, then the connection is closed. No
  stream open: `idle_timeout` from when the last one closed, then GOAWAY;
  PING and WINDOW_UPDATE do not reset it. The loop times the connection in a
  new phase, `PH_H2`, at the engine's deadline, and on expiry asks the engine
  instead of closing; while a write waits on the socket it keeps `PH_WRITE`.

## Tests

- `test/test_h2_conn.c` (now 10,599 checks): `t_body_budget` (credit held
  until the answer, two bodies past the budget, a dropped stream's bytes
  credited at once), `t_output_queue` (window-blocked DATA counted, the cap,
  a reset dropping its body), `t_timers` on a fake clock (preface, idle with a
  PING, body progress resetting one stream, a stream with its handler
  untimed, stalled output, a header block left open). Clean under UBSan.
- `test/test_https_native.ml`, the `http2` case: 32 requests in one write with
  `/slow` (parks 1.5 s) first, all 31 others answered within 1 s; a request
  sent 0.3 s after a parked `/slow` answered first; an h2c connection sending
  only PINGs closed after the 2 s idle timeout with a GOAWAY; a client that
  disconnects with three `/slow` handlers parked, then the server still
  serving. Each new check was run red first: with take-back disabled (all 31
  waited 1.5 s), with one job per connection (the late request waited), and
  with step 5's read-reset timer (still open after 8 s of PINGs).
- h2spec 2.6.0 `--strict`: 147/147 over h2c and TLS (`scripts/h2spec.sh`).

Not run: ASAN on the event-loop path, h2load numbers.
