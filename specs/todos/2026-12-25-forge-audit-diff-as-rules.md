# forge audit: the baseline diff as Datalog rules

Logged 2026-12-25.

`forge audit` decides what changed since `forge.caps.lock` in OCaml
(`Cmd_audit.diff_grants`). With `needs(P, C)` for the current sets and
`base(P, C)` for the recorded ones, the capability half is three rules with
negation:

    added(P, C)   :- needs(P, C), base_pkg(P), not base(P, C).
    dropped(P, C) :- base(P, C), pkg(P), not needs(P, C).
    new_dep(P)    :- pkg(P), not base_pkg(P).

and each reported change could then carry the dependency path
(`forge audit --why` has the `reaches` rules already).

Blocked on grants. Whether a grant entry adds nothing to the recorded ones is
decided by `Capture_set.scope_covers` (the lattice, then path, host and name
scopes). A rule cannot call it, and there is no March version of it outside
the run-time policy in `stdlib/authority.march`. Either expose that
comparison, or have OCaml forge hand over `covered(P, Entry)` facts as it
hands over the lattice today.

Hold the result equal to `Cmd_audit.diff_grants` on generated baselines before
switching, the way `forge/test/test_forge_march.ml` holds the moved commands.
