# ocap 8c: the capture-set fix writes the narrow form on an arrow (2026-12-03)

Found migrating bastion to 0.9.0 (its commit "Migrate to March 0.9.0 written capture sets"):
the `capture_exceeds_signature` machine fix for a bare result arrow wrote the inferred set on
the arrow alone, `fn serve(cfg) : (Conn -> Conn needs IO.FileRead)`. A position inside a
written set takes the nearest set above it (8c-2), so both `Conn`s then capture
`IO.FileRead`; `Conn` holds function values, and every public `fn f(conn : Conn)` (bare:
captures nothing; bastion has 106) refuses the conn the plug returns with `capture_into_pure`.
The fix-applicability verifier saw the new error and downgraded the fix to a guess, so
`forge fix` skipped it (bastion: 2 fixes applied, 6 errors left, the three `Static.serve*`
plugs among them), and the right form had to be written by hand:
`((Conn needs ()) -> (Conn needs ()) needs IO.FileRead)`.

The `capture_into_pure` parameter fix had the same shape: `p : Conn -> Conn needs c` makes
`p(conn)`'s result capture `c`, so the callee's own body is then refused where it passes that
result to a bare `Conn` parameter.

## What changed

`lib/typecheck/capture_fix.ml`: `narrow ~keeps ~keeps_in ~top_role w t` renders a bare
written type `w` (with its capture shape `t`) with `needs ()` on each position inside it that
can hold a function value (`Capture_ty` gives it an own set: an arrow, or a declared type with
function-typed fields) and that is not one the set must stay on. It returns `None` when it
changed nothing, so a type whose inner positions hold no function value (`Int -> Int`,
`Client`) keeps its text exactly as written, and when the type cannot be printed back (a
refinement, a session channel), so the fix falls back to the old form. A set already written
inside the type, and a type variable, are left alone. `needs` inside a type's parentheses or a
tuple is always parenthesised (`List((Conn needs ()))`): the parser rejects it bare there.
`param_type_span` and `replace_in` let the parameter fix replace a whole written type.

`lib/typecheck/capture.ml` (only the fix construction, in `analyse`'s signature section):
`result_fix` and `param_edit` (through the new `param_narrow`) call it.

## The rule

Each position has a role relative to the function being fixed:

- **Out**, a value the function hands out: what a returned closure returns; what the function
  passes to a callback parameter. The body is what produces it, so the inference knows: the
  set stays on it (bare, taking the set) when its own set, or that of an Out position inside
  it, reaches something. For a result: `get local v` is non-empty (a scope, a tracked handle,
  or untracked) or a parameter's input flows into it (`back v`), i.e. it runs what a parameter
  carries. For a parameter: `get local v` is non-empty. Otherwise `needs ()`.
- **In**, a value the function is handed: what a returned closure is given; what a callback
  parameter returns. Nothing in the body says what a caller will pass, so this is the
  conservative call: `needs ()`. A plug's `Conn` passes from its parameter to its result, and
  a parameter bounded by the set paired with a pure result would let a caller launder a
  capturing conn through it; `needs ()` on both is the pairing that type-checks at every
  caller that hands the plug pure conns, which is what bare-`Conn` code has. For a parameter
  fix there is call-site evidence: when a call site passes an argument that captures at a
  position inside the parameter's type (a nested `b_top = false` bound with a verdict), the
  bound does not say which position, so no In position of that parameter is narrowed.

So the plug gets `((Conn needs ()) -> (Conn needs ()) needs IO.FileRead)`, a plug whose
returned conn holds a closure that reads files (bastion's `IslandSocket.plug` shape) gets
`((Conn needs ()) -> Conn needs IO.FileRead)`, a plug wrapper that runs its callback gets
`((Conn needs ()) -> (Conn needs ()) needs c)`, and the parameter fix writes
`p : (Conn needs ()) -> (Conn needs ()) needs c`. A returned closure that takes a callback,
`(Int -> Int) -> Int`, becomes `((Int -> Int needs ()) -> Int needs S)`: it then accepts only
pure callbacks, the price of the conservative In rule (the old form accepted callbacks up to
`S`). The fix verifier still checks every fix before it is marked machine-applicable.

## Evidence

- `test/test_captures.ml`: "the arrow-only set form makes a caller refuse the plug's result"
  pins the failure the old form causes; "forge fix keeps the positions inside a plug's set
  pure" runs `forge fix` on a plug over `type Conn = Conn(Int, List(Int -> Int))` whose
  result a public `fn pipeline(conn : Conn)` passes to a bare `halt(conn : Conn)`, and requires
  the narrow text and a clean check after. Red before (the old fix was a verifier-downgraded
  guess, so `forge fix` left the source unchanged), green after. Two more cases pin the
  result-reaches-the-set form and the parameter fix.
- bastion at the parent of its migration commit (1c915ba), `forge fix` then `forge check`:
  before, 2 fixes applied in the arrow-only form (`IslandAssets.plug`,
  `IslandSocket.plug`), both of which the migration had to rewrite by hand, and 6 errors left.
  After, the same 2 fixes are applied and are now exactly the migration's hand-written text
  (`((Conn needs ()) -> (Conn needs ()) needs (IO.FileRead, IO.Process))` and
  `((Conn needs ()) -> Conn needs IO)`); the same 6 errors are left. `Static.serve_with_config`'s
  fix now has the right text too but stays a guess: applying it makes its two wrappers
  (`serve`, `serve_with_prefix`, which return its result through a bare `Conn -> Conn`) report
  the same code, so the verifier sees one `capture_exceeds_signature` become two. That is the
  verifier's per-fix cascade rule, not the form; it is left open.

## Docs

`specs/lang/capabilities.md` ("Writing capture sets in a public signature") and the
`capture_exceeds_signature` explain page describe the form; `docs/` regenerated.
