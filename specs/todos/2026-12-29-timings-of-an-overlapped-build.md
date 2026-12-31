`[P4]` `--timings` shows a build that proves first, not the one users get (2026-12-29)

Under `--timings` the proofs run before lowering, as before the overlap, unless `MARCH_PROOF_OVERLAP=1`
is set (`Proof_overlap.wanted`). Each stage then keeps its own line and the lines add up to the total,
which the scripts that read them rely on. But the total is not that of an ordinary build: on forgepm it
is about 4.5 s longer on 4 cores.

With the variable set, the child's stages are not in the list; the parent has one line,
`proofs-joined`, for how long it waited. To make the overlapped build the default here, the child must
report its own stage times, printed as a separate list that is not added to the total, and
`scripts/compile-time-bench.sh` and other readers must accept both.
