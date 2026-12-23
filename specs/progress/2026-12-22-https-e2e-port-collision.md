# https e2e tests: the server's ports could collide

`test (ubuntu-24.04, rest)` failed on PR #1649 (run 51159193661) in
`https server (compiled, end-to-end) / http2_stop`: the server panicked at startup with
"HttpServer.listen: port 46449 is given to more than one listener".

Cause, in the tests: every port was picked by `Test_http_native.pick_free_port` (bind port 0,
read the number, close), separately. Nothing stopped the kernel from handing the same number out
again, so the main port (picked in `with_compiled_server`) could equal a listener port the test
had picked a moment earlier for `MARCH_TEST_*_PORT`, and the three listener ports could equal
each other. The startup retry only re-picks on a message it knows as a clash, and this one is not.

Fix:
- `test/test_https_native.ml` `listener_ports` returns three distinct ports.
- `test/test_http_native.ml` `with_compiled_server` never picks a main port that a
  `MARCH_TEST_<NAME>_PORT=<n>` entry of `extra_env` already holds.

No change to the server or the runtime. The group passes locally (23 tests); the race itself
cannot be forced, so the fix is by construction.
