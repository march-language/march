# Flake: `control_certs_restart` hits its 60 s release-follow deadline under ASan

`sanitize-gate (1/3)` failed once in the two-node scenario `control_certs_restart`, with no
sanitizer report (#1687, head `fd71bdff8`, run 51844235863 attempt 1, job 160281838748,
2026-12-25). The other 132 swept programs were clean:

```
two-node[control_certs_restart]: the release did not halt on c's refusal of X:
hcr_deploy: release 1798233717541 did not finish within 60 s
```

The PR changed only the ghost name check in `lib/desugar/ghost.ml`, which cannot slow a running
cluster. The re-run of the same head passed.

## The deadline

`test/two_node/control_certs_restart/scenario.sh:87`:

```sh
if FOLLOW_S=60 "$HCR" certs "$work/keys" "$eps" "cert:c:$work/x/c.cert" > ... ; then
```

`FOLLOW_S` is how long `test/hcr_deploy.ml` follows a release (`Cluster_deploy.follow
~timeout_s`, the "did not finish within" message in `forge/lib/cluster_deploy.ml`). It is a
deadline that declares a failure, and it is a literal 60. It is not multiplied by `TIME_SCALE`,
the factor `scripts/two-node.sh` sets to 5 under `MARCH_SANITIZE`
(`specs/progress/2026-10-05-two-node-asan-time-scale.md`).

Every other wait in this scenario is scaled: `ctl_until` multiplies its limit by `TIME_SCALE`
(`test/two_node/control_plane/lib.sh`), and that file's own release helper uses
`FOLLOW_S=${FOLLOW_S:-$(( 90 * TIME_SCALE ))}`. So under ASan the scenario gives a node 300 s to
report again after a restart, then gives the release that follows only 60 s to reach its halt.

This step runs right after node c restarts. The release has to reach c, c has to refuse the
certificate, and the leader has to record the halt. That is the slow path the scale exists for.

## Same missing scale elsewhere

Two more literal `FOLLOW_S` values are not scaled. Neither has been seen failing:

- `test/two_node/control_certs/scenario.sh:97`: `FOLLOW_S=60`, also a release that must halt.
- `test/two_node/hcr_role_policy/scenario.sh:154`: `FOLLOW_S=90`.

## To do

- Scale the three literals: `FOLLOW_S=$(( 60 * TIME_SCALE ))` (and `90`). Without
  `MARCH_SANITIZE`, `TIME_SCALE` is 1, so the normal two-node job does not change.
- Check that a longer follow cannot hide a real failure. In the two `certs` steps the release is
  expected to halt, and the scenario then greps for the exact `HALTED on c: ...` line, so a
  release that never halts still fails. It only fails later.
- Confirm under ASan: run the scenario a few times with `MARCH_SANITIZE=1` on a 2-CPU machine
  and note how long the halt takes. If it is routinely near 60 s, that is worth its own look
  (why a refusal takes that long), separate from the scale.

Policy until fixed (steward skill, `sanitize-gate`: other two-node scenarios): one re-run;
append the run URL and the log lines to this file. Do not raise the number without the scale.
