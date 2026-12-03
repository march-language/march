# A capture-set result fix that its wrappers re-report is only a guess (2026-12-03)

Found checking `forge fix` on bastion at 1c915ba (parent of its 0.9.0 migration), after
`specs/progress/2026-12-03-ocap-capture-fix-narrow-form.md`.

`Static.serve_with_config(cfg) : Conn -> Conn` gets the right `capture_exceeds_signature` fix,
`((Conn needs ()) -> (Conn needs ()) needs IO.FileRead)`, but `Static.serve` and
`Static.serve_with_prefix` return its result through their own bare `Conn -> Conn`. Applying the
fix moves the error onto both wrappers, so the fix verifier (`bin/fix_verify.ml`) counts one
`capture_exceeds_signature` becoming two and downgrades it to maybe-incorrect; `forge fix`
skips it and the three signatures are written by hand.

Options: let a result fix carry the same edit for every public function in the file whose
result is the fixed function's result (a callers-of closure, as the parameter fix already does
for the callee), or let the verifier accept a fix whose new diagnostics of the same code each
carry a machine fix that verifies in the batch.
