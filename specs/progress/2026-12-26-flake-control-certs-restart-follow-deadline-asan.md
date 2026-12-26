# Flake: `control_certs_restart` hit its 60 s release-follow deadline under ASan

**Fixed:** 2026-12-26

`sanitize-gate (1/3)` failed once in the two-node scenario `control_certs_restart`, with no
sanitizer report (#1687, head `fd71bdff8`, run 51844235863 attempt 1, job 160281838748,
2026-12-25). The other 132 swept programs were clean:

```
two-node[control_certs_restart]: the release did not halt on c's refusal of X:
hcr_deploy: release 1798233717541 did not finish within 60 s
```

That PR changed only the ghost name check in `lib/desugar/ghost.ml`, which cannot slow a running
cluster. The re-run of the same head passed.

## The deadline

`test/two_node/control_certs_restart/scenario.sh:87`, before the fix:

```sh
if FOLLOW_S=60 "$HCR" certs "$work/keys" "$eps" "cert:c:$work/x/c.cert" > ... ; then
```

`FOLLOW_S` is how long `test/hcr_deploy.ml` follows a release (`Cluster_deploy.follow
~timeout_s`, the "did not finish within" message in `forge/lib/cluster_deploy.ml`). It is a
deadline that declares a failure, and it was a literal 60. It was not multiplied by `TIME_SCALE`,
the factor `scripts/two-node.sh` sets to 5 under `MARCH_SANITIZE`
(`specs/progress/2026-10-05-two-node-asan-time-scale.md`).

The scenario's `ctl_until` waits are scaled: `ctl_until` multiplies its limit by `TIME_SCALE`
(`test/two_node/control_plane/lib.sh`), and that file's own release helper uses
`FOLLOW_S=${FOLLOW_S:-$(( 90 * TIME_SCALE ))}`. So under ASan the scenario gives a node 300 s to
report again after a restart, then gives the release that follows only 60 s to reach its halt.

This step runs right after node c restarts. The release has to reach c, c has to refuse the
certificate, and the leader has to record the halt. That is the slow path the scale exists for.

## The fix

The four literal release-follow deadlines in the two-node scenarios are now multiplied by
`TIME_SCALE`:

- `test/two_node/control_certs_restart/scenario.sh`: `$(( 60 * TIME_SCALE ))`, the one that failed.
- `test/two_node/control_certs/scenario.sh`: `$(( 60 * TIME_SCALE ))`, also a release that must halt.
- `test/two_node/hcr_role_policy/scenario.sh`: `$(( 90 * TIME_SCALE ))`.
- `test/two_node/hot_new_slot/scenario.sh`: `FOLLOW=$(( 90 * TIME_SCALE ))`. The kill timer around
  the release is `FOLLOW + 60`, so it grows with it.

The last three were not seen failing; they had the same gap. Without `MARCH_SANITIZE`,
`TIME_SCALE` is 1, so the normal two-node job keeps the same deadlines.

A longer follow does not hide a real failure. In the two `certs` steps the release must halt, and
the scenario then greps for the exact `HALTED on ...` line, so a release that never halts still
fails, only later.

`hot_new_slot` also has its own poll helper, `cp_until`, with four 40 s limits. It now multiplies
its limit by `TIME_SCALE`, as `ctl_until` does.

## Not established

How long the halt takes under ASan was not measured. If the scenario fails again at 300 s, the
deadline is not the cause: look at why the refusal takes that long.
