`[P2]` The reload server never guards SIGPIPE: a client that hangs up mid-reply likely kills the node (2026-12-07)

Found while debugging `hcr_deploy reload ... SLOTS` in the `hot_new_slot` scenario (Task 9): a
node vanished with nothing on stderr after a probe client timed out and closed with a request
still queued. `runtime/march_reload.c` neither ignores SIGPIPE nor sets `SO_NOSIGPIPE` /
`MSG_NOSIGNAL` on its replies; `runtime/march_http.c:513-521` does. Likely but not reproduced on
purpose.

Fix: `MSG_NOSIGNAL` (Linux) / `SO_NOSIGPIPE` (macOS) on the accepted socket, plus a regression
test that closes a client before the reply is written and asserts the server still answers.
