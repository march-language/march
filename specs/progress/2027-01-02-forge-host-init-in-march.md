# `forge host init` runs in March

2027-01-02. Part of phase 6 of `specs/plans/2026-12-30-forge-in-march-plan.md`, and the first command in March that changes a
server.

Moved (`forge/march/`): `host_init` (what each host should look like, the script that makes it so, the host records, the
cluster secret, the certificates it keeps) and `remote` (run a script on a host through ssh). It uses the topology modules, the
certificates of `cmd_cluster` and the key files of `signing_key`. `hcr_manifest` now also reads how a role reaches each
capability (`via=`), which the node's policy needs.

What a host gets is one shell script, and it is byte for byte the OCaml code's. So what `forge/test/test_host_init.ml` shows
about that script, in a scratch directory and in a container, holds for both. The script is given to ssh on its standard input,
never in an argument, because it holds secrets.

`forge deploy` still uses `forge/lib/host_init.ml` for the policy of a pool, and `Remote` for its own scripts.

Tests: `forge/test/test_host_init_march.ml`. A stand-in `ssh` keeps the script and how it was called, and gives a prepared
answer. Compared are the scripts, the calls, the report, the exit status, and every file under `.forge/` with its mode: three
hosts with odd answers, `--no-firewall`, an isolated pool with a control plane, old records, hosts that fail, and ten refusals.
A secret or a certificate that one version makes has to be used as it is by the other, in both directions, and the
certificates have to say the same.
