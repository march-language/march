`[P1]` The capture fix wrote `needs ()` inside a curried callback's own arrow chain (2026-12-06)

Found applying `forge fix` to augur on 0.9.0: for a callback of three or more arguments,
`f : Acc -> Int -> Int -> Acc`, the `capture_into_pure` fix wrote
`f : Acc -> (Int -> Int -> Acc needs ()) needs c`. That type then rejected every call site with
`capture_exceeds_param` ("captures at most `()`"), so the "machine-applicable" fix turned one
warning into an error per caller.

**Cause.** `Capture_fix.narrow` writes `needs ()` on each position inside the arrow that can hold
a function value and that the inference does not say carries the set. It treated an arrow's
result as such a position even when the result is itself an arrow. But `A -> B -> C` is how a
two-argument function is written, and the set at the end of the chain covers every arrow of it
(`Capture.spine_set`): the inner arrow is the same function's next argument, not a value it
returns. A two-argument callback never hit it (its result is not an arrow); three arguments did.

**Done.** In `Capture_fix.narrow`'s `inside`, an arrow whose result is an arrow continues the
chain (its own parameters and final result are still narrowed) instead of being narrowed as a
position. Golden: `test/errors/capture_into_pure_3` (the fix is applied and re-checked,
`after fix: exit 0`).
