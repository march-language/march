# `@[stdlib_internal]` diagnostics name a "handle API" that cluster modules don't have (2026-11-12)

The function gate's message is fixed text: "`NetKernel.send_frame` is internal to the standard library; use the handle API in `NetKernel`." That fits `Socket`/`File`; it is wrong for the cluster plumbing (`NetKernel`, `NodeSend`, `ClusterConn`, ...), whose public route is `ClusterNode`. Let `@[stdlib_internal]` carry an optional hint (attribute arguments are not parsed for it today) or default to a generic "internal to the standard library" with no pointer, then regenerate the errors corpus (`UPDATE_ERRORS=1 ./_build/default/test/run_errors.exe -e`, review `git diff test/errors/`) and the exact strings in `test/test_stdlib_only.ml`.


## Fixed (2026-12-14)

`@[stdlib_internal]` takes an optional string literal, the hint. The typechecker stores it
with the function (`stdlib_internal_fns` is now `name -> (shown, scheme, hint option)`) and
the call-site and `use`-name errors append it: "`X` is internal to the standard library;
use the handle API in `Socket`." Without a hint the message is unchanged.

50 attributes in socket.march, http_server.march, cluster_conn.march, net_kernel.march,
node_call.march, node_queue.march, node_send.march and peer_registry.march carry a hint.
The parser accepts the one-string form (tree-sitter's grammar already accepts any
attribute payload). Test: test_stdlib_only "internal fn hint is in the message".
