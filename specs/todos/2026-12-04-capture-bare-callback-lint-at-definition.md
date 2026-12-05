# Flag a bare callback parameter of a public function at its definition

Since 0.9.0 a bare function type in a public signature captures nothing. A library whose
own body never passes a capturing closure compiles clean, and the first sign of trouble
is `capture_into_pure` in a *caller's* code, which the caller cannot fix (`forge fix`
won't edit a dependency, see `specs/progress/2026-12-04-capture-fix-cross-file-callee.md`).

## Repro

forgepm on march main b70c984, with bastion and conduit main: 6 `capture_into_pure`.
Two are bastion's (`Bastion.Health.check(name, probe : () -> Result((), String))`,
`IslandSocket.register_with_dataflow(..., render_fn : String -> String, ...)`); bastion's
own `forge build` is clean.

## Proposal

A warning at the definition (say `capture_bare_callback`), opt-in or on for a `type = "lib"`
package: a public `fn` with a parameter whose type is (or contains, at top level) a bare
function type, whose fix writes `needs c` on the parameter and on the result/clause where
the body runs it (the same edit `Capture.callee_fix` builds today, with the `migrate` mode
of `scripts/capture-migrate.sh` as the selector of parameters). Deciding "likely to be
passed capturing closures" precisely is the open question; the simplest defensible
policy is every public HOF in a library package, with a way to say "pure on purpose"
(writing `needs {}` or similar).

## bastion functions with bare callback parameters (main a002723)

For a later bastion PR, not done here:

- `Router.get/post/put/patch/delete(router, pattern, handler : Conn -> Conn)`,
  `Router.action(..., handler : Conn -> ActionResult)`, `Router.fallback(router, handler : Conn -> ActionResult -> Conn)`
- `FallbackController.new(handler : Conn -> ActionResult -> Conn)`
- `Bastion.Server.start_plug(plug : Conn -> Conn, opts)`, `start_plug_at(host, plug, opts)`
- `Health.check(name, probe : () -> Result((), String))`
- `IslandSocket.register`, `register_with_dataflow`, `register_with_merge`,
  `register_with_child_handler`, `register_with_event_handler`, `register_full`
  (`update_fn`, `render_fn`, `merge_fn`, `child_fn`)
- `Islands.validate_server_island(render_fn : String -> String, ...)`
- `Idempotency.protect(conn, handler_fn : () -> Conn)`, `protect_with(conn, handler_fn, opts)`
- `PubSub.subscribe(topic, sub_id, send_fn : String -> String -> ())`
- `Channel.new_conn(topic, conn_id, push_fn : String -> String -> ())`
- `Cmd.http_get/http_post(..., handler : String -> a)`, `Cmd.load_local(key, handler)`
- `TestIsland.render_island/update_island/assert_renders_contains` (testing helpers)
- `TestChannel.intercept(topic) : () -> ()` (a bare function *result*)
- `Js.add_event_listener(el, event_name, handler : JsEvent -> a)` (browser target)
