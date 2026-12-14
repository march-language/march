# HTTP servers: a panicking handler gets a 500, not a dead process

**Done 2026-12-13.** A panic in a request handler (`panic`, a failed match, division by
zero) reached `march_panic`'s unhandled path, which reports and exits: one bad request
took down every connection of the compiled server. The interpreter's server
(`lib/eval/eval_net.ml`) already caught it and answered 500.

**Change:**
- `march_call_catching(fn, clo, arg, &msg)` in `runtime/march_runtime.c` runs a closure
  under the same catcher `__try_call_val` uses: frame and authority marks unwound on a
  panic, and the catch counts as handling, not a crash. It returns NULL and the message
  when the closure panics.
- `march_http_call_pipeline` (`runtime/march_http_internal.h`), which all three call sites
  use (thread-pool single request, thread-pool pipelined batch, event loop), runs the
  pipeline through it and logs the panic on stderr
  (`march_http_log_handler_panic`, one write).
- The NULL result was already answered at every call site: a 500 `Internal Server
  Error`, then the connection closed.
- The interpreter's 500 now has the same body and `Connection: close`.

**Limits:**
- What the handler had allocated before the panic leaks, as with `__try_call_val`: about
  0.5 KiB per panic in a load test of about 8,700 panics in 6 s, during which the server
  answered every other request.
- A stack overflow is a signal, not a panic, and still ends the process.
- A panic in the middle of a pipelined batch: the client sees the responses before it and
  then the close; the 500 itself can be lost to the reset the close sends while later
  requests sit unread (unchanged behaviour of the NULL path).

**Tests:** `test/test_http_native.ml` `run_panic_e2e`, on the thread-pool, event-loop and
interpreter servers. Each sends 20 panicking requests (`panic` and division by zero), each
answered 500 with the process alive, then (compiled only) a keep-alive connection whose
second request panics, then a `/ping` that must still answer.
