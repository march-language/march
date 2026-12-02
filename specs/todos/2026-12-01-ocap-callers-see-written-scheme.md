`[P3]` Callers of a public function see its written capture scheme (2026-12-01)

Since ocap phase 8c-2 a public function's written signature bounds its body at every public
position (a bare arrow captures nothing, a written set is checked), but its *callers* still use
the scheme inferred from the body (plan `specs/plans/2026-11-29-ocap-p8c-public-signatures-plan.md`,
"Rulings for 8c-2"). So a caller can see less than the signature says, never more, and a body
change that stays inside the signature can still change a caller's verdict.

Switch callers to the written scheme where every position of the signature is written (bare or
with a set), keeping the inferred scheme for unannotated parameters and results. Done when a
test shows a caller's verdict unchanged by a body edit that stays inside the signature, and the
capture oracle (`test/captures/oracle/`) and the stdlib sweep stay clean.
