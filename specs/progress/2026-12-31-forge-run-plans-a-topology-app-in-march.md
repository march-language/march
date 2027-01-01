# `forge run` plans a topology app in March

2026-12-31. Round 5d of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge run` on a topology app, with or without `--processes`, is two steps now. The first loads the topology, builds, and
works out which processes to start. The March program does it (`forge/march/topology_run.march`, `forge-march
topology-plan`) and writes the plan to a file. The second picks the ports and starts, watches and stops the processes
(`Topology_run`, `Procs`). It stays in OCaml: March cannot start a process in a session of its own, signal a process
group, or wait for the output of several processes at once.

`Topology_run.plan_here` is the first step in OCaml. forge uses it without the March program, with a toolchain too old
for `march topology-index`, and when it cannot work out the flags of `--hot-reload` (it then says why).
`forge test --upgrade-from` starts the old version through the same two steps.

Two things changed on the way:

- A library with a topology.toml was built, and then forge tried to run the line that says what was checked. Both
  versions say first that there is no program.
- With isolated pools there are several builds. The March build printed the warnings about a dependency's forge.toml
  once for each. `ForgeCmdBuild.run_after` takes the ones already printed.

Tests: `test_topology_run_agrees` in `forge/test/test_forge_march.ml` compares both on 20 projects with a stand-in compiler,
whose programs print the environment they were started in. `test_topology_run`, `test_topology_reconcile` and
`test_upgrade_from` run real programs.
