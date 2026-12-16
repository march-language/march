`[P3]` A call into a kept grant frame is never a tail call (2026-11-26)

Split out of `progress/2026-11-26-ocap-framed-mutual-tail-recursion.md`, whose
function-frame half is fixed (`Auth_rt.hop_tail_calls`). The dependency-grant half is
not: a granted package's function `f` is a wrapper that enters the grant around
`f$grant`, and the restore after the call means a crossing into the package costs one
stack frame, whatever the call's position. `hop_tail_calls` skips granted functions,
because entering their wrapper also enters the grant, which `Authority.frame_in_force`
on a function layer does not see.

Pinned by `test/cap_conformance/grant_callback_reentry.march` at 1,000 deep (3,000
overflows compiled at `--opt 0` and under node). Raise it to 10,000 when this is fixed.

Fix sketch: the same shape as `hop_tail_calls`, testing the grant's layer instead
(`Authority.frame_in_force` on `grant_layer_fn_of p`), for a tail call to a kept P
function from code already under that grant.

## Note (2026-12-15)

The fix sketch alone would not lift `grant_callback_reentry` to 10,000: there each re-entry
into `gate` comes from the app's callback, which runs under the app's captured authority, not
under the grant, so a "grant already in force" test is false at that call and the wrapper is
still entered. The sketch helps only a tail call to a kept P function from code already under
P's grant (P code whose own wrapper was dropped, or a function frame's body inside P). Pin
that shape with its own deep-recursion fixture when this is done.

## Measured 2026-12-16

"Raise it to 10,000" is unreachable, and for a reason beyond the note above: the captured lambda's
own `cap_restore` breaks the tail call with no grant involved, and node overflows the *ungranted*
`grant_callback_reentry` at 3,000. Leave that fixture at 1,000.

The real defect is the sketch's shape. A framed `ping`/`pong` inside a granted package runs 100,000
deep ungranted and overflows granted at 10,000 (`--opt 0`, node) and 100,000 (default opt);
interpreted is fine. `hop_tail_calls` skips by grant-table membership (every function of a granted
package), not by whether a wrapper is kept. Fix: a second hop pass at the end of `grants`, with a
100,000-deep fixture. After it, a compiled refusal can name a different function than the
interpreter (`pong` against `ping`); that divergence already exists ungranted. Plan:
specs/plans/2026-12-16-large-unblocked-bugs-plan.md, section 7.
