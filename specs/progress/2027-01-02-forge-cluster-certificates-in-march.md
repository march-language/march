# `forge cluster keygen`, `cert` and `revoke` run in March

2027-01-02. Part of phase 6 of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/cmd_cluster.march` makes the operator's key, signs node certificates and signs revocations. It uses the
stdlib's `NodeCert`, the module a node reads them with, so the March side has no encoder of its own. `--deliver` also sends
what was signed to a running cluster as a release. That command stays in OCaml until the release code moves, and so does
`forge host init`, which calls `Cmd_cluster.run_cert` itself.

Two things changed in both versions. A secret key file that already exists is closed to other users before the new key is in
it: its mode was only set when the file was made. And a file that cannot be written is an error, not an uncaught exception.

Tests: `forge/test/test_cluster_march.ml`. What is signed has the time and a random serial in it, so the test takes those from
the printed text, makes the certificate again with `Cmd_cluster`'s functions, and wants the same bytes from both versions. It
also has renewal, control roles, long names and lists, the modes of the files, and every refusal.
