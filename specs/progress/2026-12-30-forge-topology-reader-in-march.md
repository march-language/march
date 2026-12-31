# Reading topology.toml in March

2026-12-30. First part of round 5b of `specs/plans/2026-12-30-forge-in-march-plan.md`.

`forge/march/topology.march` (`ForgeTopology`) is the first third of
`forge/lib/topology.ml`: parse the base file and the overlay of an environment, merge
them, and read roles, pools, `[drain]`, `[backend]` and `[control]` with the place of each
key, or say everything that is wrong. No command uses it yet.

Next: what the project's sources declare. `index_project` walks the syntax tree, so the
compiler has to print it, as `march cap-scan` does for `forge cap`. After that come the
checks, the digest and the export, then `forge topology check` can move.

The OCaml reader built a pool's record with calls that report errors inside it, so the
order of its messages was the order in which OCaml evaluates a record's fields. They come
in a written order now: `start`, `initiates`, `caps`, `main`.

Test: the transcript in `forge/test/test_forge_march.ml` compares every field and message
for about 800 inputs: each key with each kind of value, overlays, and damaged files.
