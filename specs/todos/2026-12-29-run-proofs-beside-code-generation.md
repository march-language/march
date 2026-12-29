`[P2]` Run the proofs beside code generation (2026-12-29)

In a dev build, refinement and the proof passes after it (3.6 s of a 13.8 s forgepm compile) only report
diagnostics; nothing in `lib/tir`, `lib/driver` or `lib/cas` reads their results. A prototype that
forked them after inference took a forgepm body edit from 13.99 s to 10.69 s (medians of 5 alternating
pairs) and produced the same binary. It dropped the child's diagnostics.

`march check` can overlap the proofs with its capability check the same way: about 10.3 s to 7.8 s,
estimated from its stage times.

Two rules matter most. The link, source-keyed cache entries and other visible outputs wait until the
proofs have passed. Hot-reload builds do not overlap: their slot hashes read proof results.
Design and tests: R1 in `specs/plans/2026-12-29-resident-compiler-plan.md`.
