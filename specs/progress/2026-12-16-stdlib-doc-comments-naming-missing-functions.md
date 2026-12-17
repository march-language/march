# Stdlib doc comments that named functions which do not exist (2026-12-16)

From `specs/todos/2026-10-14-stdlib-doc-coverage-backlog.md` (the rest of that item stays open).

The audit listed doc text naming `Html.to_string`, `Http.get_request`, `NodeRpc.connect`,
`DistLink.monitor`, `ChannelServer.init_state` / `handle_in_msg` / `handle_leave` and
`ChannelSocket.handler`. On 2026-12-16 a grep of `stdlib/` finds only one of them left:
`DistLink.monitor` in the header comment of `stdlib/dist_supervisor.march`. `DistLink` has no
`monitor` function; a monitor is a `DistLink.encode_req` frame plus an entry in a
`DistLink.MonitorTable`. The comment now says that. The other names were already removed by
earlier doc passes.

Check: `grep -rn 'NodeRpc\.connect\|DistLink\.monitor\b\|init_state\|handle_in_msg\|ChannelSocket\.handler\|Html\.to_string\|Http\.get_request' stdlib/`
prints nothing. (`handle_leave` still matches, but as the real builtin, not `ChannelServer.handle_leave`.)
