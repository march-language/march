# A stopping HTTP server waits on open keep-alive connections (2026-12-02)

## Symptom

`systemctl restart forgepm-native` took 91 s (`State 'stop-sigterm' timed out. Killing`), and
the old process kept serving requests the whole time. Earlier restarts on 11 Nov took 63 s and
88 s, others under a second.

## Cause

`runtime/march_http.c`: the SIGTERM handler sets `g_http_shutdown`. The accept loop sees it,
closes the listener and calls `march_http_pool_stop()`, which joins every worker. A worker
serving a keep-alive connection waits for the next request with one `conn_wait` to the idle
deadline (`idle_secs`, 60 s) and never reads `g_http_shutdown`. Each request resets the
deadline, so a client sending requests on one connection (a scanner, in production) is never
idle and the join never returns. Whether a restart is slow is whether a keep-alive connection
is open at that moment. The listener is closed during the wait, so new connections are refused.

Reproduced on the server with the production binary and environment on another port:
idle server 1.0 s, after requests on closed connections 1.0 s, one idle keep-alive connection
60.3 s.

## Fix

- The idle wait runs in 250 ms slices and gives up when `g_http_shutdown` is set (a request
  already readable is still read and served).
- Once a stop is requested `keep_alive` is forced to 0, so responses say `Connection: close`;
  this ends the busy-client case. Both the pool path and `march_process_one_request`.
- A request partly received at the signal is not cut off: it keeps its header/progress
  deadlines. A client that stalls mid-request can still hold the stop for those deadlines.

## Tests

`test/test_http_native.ml`, two cases on the compiled thread-pool server: an idle keep-alive
connection open at SIGTERM (server must exit 0 within 10 s), and a client sending requests
across the SIGTERM (must be answered `Connection: close`, server must exit). Both fail on the
unfixed runtime (10 s timeout; 500 requests with no `Connection: close`) and pass with the fix.

## Not done

The event-loop server (`MARCH_HTTP_EVLOOP=1`, `march_http_evloop.c`) has its own shutdown
path and was not measured or changed. forgepm runs the thread pool (`MARCH_HTTP_EVLOOP=0`).
Interim mitigation in production: `TimeoutStopSec=10` on the unit.
