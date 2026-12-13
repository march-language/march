`[P2]` The reload server never guards SIGPIPE: a client that hangs up mid-reply likely kills the node (2026-12-07)

Found while debugging `hcr_deploy reload ... SLOTS` in the `hot_new_slot` scenario (Task 9): a
node vanished with nothing on stderr after a probe client timed out and closed with a request
still queued. `runtime/march_reload.c` neither ignores SIGPIPE nor sets `SO_NOSIGPIPE` /
`MSG_NOSIGNAL` on its replies; `runtime/march_http.c:513-521` does. Likely but not reproduced on
purpose.

Fix: `MSG_NOSIGNAL` (Linux) / `SO_NOSIGPIPE` (macOS) on the accepted socket, plus a regression
test that closes a client before the reply is written and asserts the server still answers.

## Fixed (2026-12-12)

Reproduced: `test_client_hangup_mid_reply` in `test/test_reload_activate4.c` (three clients
each queue 64 `PING`s and close at once, then a fourth expects `PONG`) killed the test
process with SIGPIPE (exit 141) before the fix.

`rl_write` in `runtime/march_reload.c` now sends with `MSG_NOSIGNAL` where the platform has
it, and `reload_server_thread` sets `SO_NOSIGPIPE` on each accepted socket (macOS/BSD), the
same guard `march_shell.c` and `march_observe.c` already used. A write to a peer that hung up
now just fails with `EPIPE`; `handle_client` then sees EOF and drops the session as before.
