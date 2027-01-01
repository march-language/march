# `listeners_pool_refuses` fails when two free ports are the same

`test/test_https_native.ml`, group "https server (compiled, end-to-end)", case 5. Seen once in a
full `stdlib` run on 2026-12-29; the same binary then passed 8 runs of the case out of 8.

```
FAIL the pool refusal does not explain itself (case ""):
The program panicked: HttpServer.listen: port 56389 is given to more than one listener [panic]
```

`Test_http_native.pick_free_port` binds port 0 and closes the socket, so the kernel may hand out
the same number twice. `listener_ports ()` keeps its own three ports distinct, but it does not know
the main port, which the test picks separately. When the main port is drawn again, the server
refuses the set-up for the duplicate port, before the refusal the test is about.

A Python copy of the same four draws gave a clash 70 times in 200,000, about once in 3,000.

**Fix.** Let `listener_ports` take the ports already in use (`listener_ports ~taken:[main] ()`) and
pass the main port in `test_listeners_pool_refuses` and `test_listener_refusals`, which picks its
ports the same way. Check the other callers of `listener_ports` for the server's own port
(`ctx.port`).

## Fixed 2027-01-01

`listener_ports ~taken:[ main ] ()` in both tests that pick their own main port. The other callers
go through `with_compiled_server`, which already avoids every `MARCH_TEST_*_PORT` in the
environment when it picks the server's port.
