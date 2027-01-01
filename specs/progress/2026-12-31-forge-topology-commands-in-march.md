# `forge topology check`, `export` and `gen` in March

2026-12-31. Rounds 5b (the check) and 5c of `specs/plans/2026-12-30-forge-in-march-plan.md`.

- `march topology-index ROOT` prints what a project's sources declare: functions, actors, protocols with their messages,
  and per function its calls and the roles it starts. `Topology.index_text` in `forge/lib/topology.ml` writes it, from the
  same index the OCaml check, the language server and `--topology` use. The names in calls are resolved there.
- `march --topology DIGEST --topology-derived FILE` prints the capabilities and roles each pool's code reaches.
  `--emit-core-ast` has them too, at the end of a dump of the whole program, after every contract was proved.
- `forge/march/topology_check.march`: the checks, the digest and the export.
- `forge/march/topology_gen.march`: the four built-in generators, with the texts of `forge/templates/topology/`.
- `forge/march/json_text.march`: `Yojson.Safe.pretty_to_string`. Nodes hash `.forge/topology.json`, so the bytes matter.
  OCaml's `Format` has a margin of 78, not 80, and since OCaml 5.4 it counts characters, not bytes.
- `forge/march/cmd_topology.march`: the commands and the plugins. A plugin's exit status is the command's own, so
  the program writes into a file to say that the compiler is too old, where other commands end with status 3.

Found on the way: a grant to a dependency that is not installed raised `Grant_error` through `forge topology export` and
`gen`. Both versions print the "derived caps unavailable" warning now. forge's own JSON escaper (`licenses`, `bench`) now
escapes backspace, form feed and DEL as Yojson does, so March has one escaper.

Tests, in `forge/test/test_forge_march.ml`:

- "a topology is checked, digested, exported and generated the same by both": 3,000 random JSON values and 1,500 random
  topologies with random sources, read by one compiled March program. They reach every message of the check. Eleven
  deliberate changes to the March code were caught; a twelfth was in code that nothing could reach, now removed.
- "forge topology check, export and gen do the same from both": the commands, with overlays, plugins, an old compiler
  and a compiler that fails, and `export` on `examples/topology_app` with the real one.

Still in OCaml: the check before a build, run or deploy (`Topology.gate`), running a topology's processes, and
`forge topology status` and `apply`, which talk to running nodes.
