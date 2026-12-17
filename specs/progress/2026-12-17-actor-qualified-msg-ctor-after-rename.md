# Actor-qualified message constructors follow the actor rename

**Done 2026-12-17.**

`lib/desugar/desugar_actor_names.ml` renames actors so same-named nested
actors stay apart, and renames every standard-library actor to its module
path (`actor Endpoint` in `SessionNode` becomes `SessionNode__Endpoint`). It
rewrote `spawn` targets, supervise child types and `<Actor>.Msg` types, but
not an actor-qualified message constructor: `Endpoint.Returned(p, from, msg)`
still named `Endpoint`, which no longer existed, so the typechecker reported
"I don't know a constructor called `Endpoint.Returned`".

In the stdlib that error is hidden, so normal builds looked fine. The REPL's
whole-program capability check (`repl_check_caps` in `lib/repl/repl.ml`)
wraps the stdlib in one program and saw the errors: the check stopped before
the capture check, and the REPL accepted a module whose `File.with_open`
handle escaped (`cap_mode_parity scoped_escape/repl`). It showed up when
`stdlib/session_node.march` switched from bare `Returned` / `Close` to the
qualified `Endpoint.Returned` / `OfferActor.Close`.

Fix: the pass now rewrites the actor part of a qualified message constructor,
in both parse forms (`ECon` with a dotted name and the pre-desugar `EField`
chain). Test: `desugar` group, "actor-qualified message ctor follows rename"
in `test/test_compiler.ml`, for a user file and a stdlib file.
