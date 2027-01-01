# A build and a run check the topology in March

2026-12-31. The rest of round 5b of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge build`, `forge run FILE`, `forge release tag` and `forge watch` in a project with a topology.toml check it before
anything else and write its digest. `ForgeCmdTopology.gate` does that now, in the program that builds, and gives the
compiler's flags for the digest. A deploy passes the environment and the pools (`--topology-env`, `--topology-pools`)
where it passed finished flags. `forge release tag` and `forge watch` used the OCaml code for the whole command in such
a project. They run in March now, but for `forge watch run`.

The toolchain a project pins can be too old for `march topology-index`. forge asks (`march topology-index --probe`), does
the check itself then, and puts `--topology-checked` in front of the command. A project without a topology.toml is not
asked.

Still in OCaml: `forge run` of a topology app (its `main` is made for the pools it runs, `Topology_run`), and
`forge deploy`, which checks through `Topology.gate` and then builds.

Tests, in `forge/test/test_forge_march.ml`: a right, a wrong and an unreadable topology with each form of build and run,
with a new and an old compiler, a toolchain that has to be installed first, a library, an environment's overlay with
pools, `release tag`, and `watch`. The stand-in compilers of those tests answer `topology-index` with the real one.
