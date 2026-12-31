# Should the capability gate look at development dependencies?

`Cmd_audit.collect` walks `[deps]` only. `forge add --dev evil`, where `evil`
declares `needs IO.Network`, in a project with a `forge.caps.lock`, is not checked. The
same goes for `[dev-only-deps]` and `[test-deps]`, for `forge deps` after an edit of
those tables, and for `forge audit`. These packages run on the machine of whoever runs
`forge test`.

Done 2026-12-30: forge said `no new authority requested (evil)`, which was not true. It
says `not checked: evil (the audit reads [deps], not packages for development or tests)`.

Still to decide: walk the other tables too, and mark their entries in
`forge.caps.lock`. An existing baseline then needs a new `forge audit --record`.
