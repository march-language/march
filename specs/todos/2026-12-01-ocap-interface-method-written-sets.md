`[P3]` Written capture sets on interface methods (2026-12-01)

Plan `specs/plans/2026-11-29-ocap-p8c-public-signatures-plan.md` ("Rulings for 8c-2") has
interface methods take written capture sets like a public `fn`, with each impl's result checked
against the method's written result (rule 3). 8c-2 did not ship it: a set written on an
interface method is still `capture_set_misplaced` (`lib/typecheck/typecheck.ml`), and nothing in
the stdlib or the repo's examples writes one. Two interface methods in the repo take a function
type; both still compile, since their bare arrows are inferred, not "captures nothing".

Done when a set on an interface method's parameter or result is accepted, an impl whose result
exceeds it is `capture_exceeds_signature`, and the explain page for `capture_set_misplaced`
no longer lists interface methods.
