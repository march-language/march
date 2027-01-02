# `forge deploy --plan` decides and prints in March

2027-01-01. The first round of phase 6 of `specs/plans/2026-12-30-forge-in-march-plan.md`, after the owner decided that deploy,
cluster, hosts and observe move too (D2).

It starts with the part that cannot break a server. forge's OCaml code still builds the patches and asks the nodes what they
run. It writes that into `.forge/deploy/<env>/build/plan.json`. `forge-march deploy-plan` reads it, with the manifests,
schemas, protocols and topologies of both versions, decides what happens to each pool, and prints the six parts of the plan.
A file it cannot read gives exit 3 with nothing printed, and OCaml answers. `forge deploy` without `--plan`, and the plan of an
environment with a `[control]` section, still use the OCaml classification.

Moved (`forge/march/`): `hcr_manifest`, `schema_diff`, `protocol_versions`, `topology_digest`, `deploy_plan`,
`deploy_plan_text`, `cmd_deploy_plan`, and `json_read`, which they share.

The comparison found a compiler bug: with `--opt 2`, a `None` passed to a lambda could crash
(`specs/progress/2027-01-01-erased-parameter-was-declared-nonnull.md`).

Tests:

- `forge/test/test_deploy_plan.ml`: every input its cases classify is also written out as the files forge would keep, and the
  March plan has to be the same text. 600 random inputs get the same treatment; the test fails if one of the seven kinds of
  answer comes up fewer than ten times.
- `test_deploy_plan_agrees` in `forge/test/test_forge_march.ml`: the real command and the real compiler, with a host that never
  answers: nothing deployed, nothing changed, and then changes to the code, an actor's state, a protocol and the topology.
