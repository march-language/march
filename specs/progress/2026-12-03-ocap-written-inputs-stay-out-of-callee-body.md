# A dependency's capture errors no longer depend on how an app calls it (2026-12-03)

0.9.0 release blocker, found migrating bastion to written capture sets.

## Symptom

bastion's `forge check` was clean, but an app that piped a `Conn` from
`IslandSocket.plug` (result `((Conn needs ()) -> Conn needs IO)`) into
`IslandAssets.plug`'s returned function (written `((Conn needs ()) -> (Conn needs ()) needs ...)`)
got, inside bastion's own file:

```
lib/islands/island_assets.march:86:17: error: `conn` of `serve_js` takes a `Conn` that
captures nothing, but this one captures `IO`. [capture_into_pure]
```

The same happened for a plain parameter: `fn f(b : Box) : Box do serve(b) end` in a
dependency, called by an app with a capturing `Box`, was reported at the app's call (right)
and again at `serve(b)` inside the dependency (wrong).

## Cause

`lib/typecheck/capture.ml`, `finish_inst`: every instantiation of a scheme links each
instance variable back to the scheme's variable with a grounding edge, and the final ground
solve that rule 2 (`verdict`) reads follows those edges. So what a caller passed to a written
parameter, or to a parameter of a function value returned through a written result type,
flowed into the callee's body, and the body's own bounds (`serve_js`'s bare `conn`) were
judged against it. `written_view` already gave callers the written scheme ("callers see the
signature"), but the reverse direction still went through the body.

## Fix

- `written_view` records each input position the signature writes (`sc_written_in`: the
  parameters' sets, and the sets of the parameters of a returned function value) with the
  scopes written there. `finish_inst` marks those grounding edges `written_in`.
- `analyse` runs a second ground solve, `solve ~body:true`, in which a `written_in` edge
  carries tracked handle names only. Rule 2's `verdict` reads it. The plain ground solve
  (the per-site sets, which the run-time capture oracle checks, and the escape check) still
  follows every edge, so those stay sound.
- The body sees a written input as what the signature lets in: `state_of` seeds each such
  variable with its written scopes. So `fn f(b : Box needs IO.Console)` passing `b` to a bare
  parameter is reported by the dependency's own check, whatever the caller passes.
- `verdict`'s symbolic "what `x` carries" check now also covers a returned function's
  parameter written with a capture variable (`((Box needs c) -> Box)` passing it to a bare
  parameter), named by that variable.
- The caller side, which is where the error belongs: `call_named` adds a rule 2 bound for each
  parameter of the function value a call returns, from the written result type
  (`returned_params`). Passing that function more than its parameter's written set is
  `capture_into_pure` / `capture_exceeds_param` at the call that returned it, worded
  "`Dep.assets` returns a function that takes a `Box` that captures at most `()`, but it is
  given one that captures `IO`." Without it the cut would have been a soundness hole: the
  body is now checked assuming the written set.

## Tests

`test/test_captures.ml`, group "dependency code" (two packages, the dependency on
`MARCH_LIB_PATH`):

- a returned function's written parameter is checked at the caller (and nothing is
  reported in `dep.march`);
- a pure value for it is clean;
- a bare parameter is checked at the caller, not in the body;
- a written input's scopes seed the dependency's body (the dependency's own error, with a
  pure caller).

The first and third fail before the fix (the error is in `dep.march`); the fourth fails
before it (no error at all).

## bastion

With this build and the four `IslandAssets` handler widenings (`conn : Conn needs c`)
reverted, bastion's own check has one finding, at its own caller: `BastionServer.spawn_n`
passes the server's `Conn` (not tracked, so any authority) to the function `Router.to_plug`
returns, whose result type `Conn -> Conn` says it takes a `Conn` that captures nothing. That
is the rule that already made bastion write `Router.dispatch(..., conn : Conn needs c)`.
With `to_plug(router : Router) : ((Conn needs c) -> Conn)` bastion checks clean, and the
scaffolded app gets two findings, both in its own `main`: it passes the server's `Conn` to the
functions `IslandSocket.plug` and `IslandAssets.plug` return, whose parameters are written
`(Conn needs ())`. Before this fix the same flow surfaced inside bastion's body instead (and
`Static.serve`'s, written the same way, was not reported at all).

The honest signatures take `(Conn needs c)`. Writing that on the two island plugs makes
bastion's own check ask for the four handler widenings (`serve_js` and the rest), whatever
the caller does; it then goes on to `Static.serve` / `serve_with_config` and to the app's
`Middleware.logger(conn : Conn)`: bastion's bare `Conn` positions assume a pure `Conn`, and
the server's is not tracked. That is a bastion signature migration, not a compiler bug.
