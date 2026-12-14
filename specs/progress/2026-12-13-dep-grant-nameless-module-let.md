# A dependency's `let _ = ...` is checked against its grant

Fixed 2026-12-13. A deferred minor from the nested-grants final review (PR #1484,
specs/progress/2026-11-22-ocap-nested-manifest-grants.md): "a module-level let in A that calls
B may not be a root of the edge's compile-time check".

Measured first. A named module-level `let` was already a root of the check: `let found =
Nb.read_it()`, a `let` holding a lambda, a tuple-pattern `let`, and a `let` in a nested
module were all reported (`Nl.found → Nb.read_it`). The gap was a `let` that binds no name:
`let _ = Nb.read_it()`. `Typecheck_caps` keys a module-level binding's references by the
names its pattern binds, and a wildcard binds none, so its body recorded no key. Nothing
rooted it, and the build passed while the call ran at module start. The same hole was in the
check of a grant the app itself makes to a package. The entry module's own `let _ =` was
never affected: the `cap_needs` body scan reports it.

Now a binding whose pattern binds no name is keyed `let@<line>` (a name no source can
write), so it is rooted like any other: `Nl.let@7 → Nb.read_it`.

Test: `test/test_dep_grants.ml` "nested: a module-level let in A" (fixtures
`test/dep_grants/deps/nest_l`, `test/dep_grants/apps/nested_let`), which failed before.
